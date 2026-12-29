// Small post passes as compute kernels; render-pass merging and command-buffer splitting. Ported from the measured lab
// build (perf-lab src/cbsplit.m), with its fixed values: split at 64 render passes, merging on.
//
// Command-buffer splitting. Measured on an M3 Max (macOS 27.3): the 81st render pass of a command buffer stalls the GPU
// for ~0.7-0.9 ms (reproduced in a standalone Metal program on an otherwise idle GPU). PoE2 encodes ~120 small
// post-processing passes (blur and mip chains) in one command buffer, so it pays that stall every frame. When an
// "Engine Command Queue" command buffer reaches 64 render passes (small passes run as compute don't count), its
// remaining work goes into a fresh command buffer on the same queue. Everything the game calls on its command buffer afterwards (encoders, events, present, residency
// sets) goes to the newest part; when the game commits, all parts are committed back to back, so the queue keeps the
// order (the game encodes command buffers on several threads in parallel and commits them in order on one thread).
// Completion and scheduled handlers are attached to the last part and still receive the game's own command buffer.
// (Standalone, clean GPU: 121 passes 4.9 -> 4.4 ms.)
//
// Render-pass merging: a pass that loads every attachment the previous pass stored continues that pass's encoder
// (its endEncoding is deferred until it is clear whether the next pass continues it).
//
// Small passes as compute: on this GPU every render pass costs ~25-35 us however small; a compute dispatch ~2-5 us. The
// game's blur/mip chains are ~100 one-draw fullscreen passes per frame with a handful of pixel shaders, reimplemented in
// src/p2c_kernels.metal. Such a pass becomes a proxy encoder: if its pipeline runs one of those shaders and its draw is
// the usual fullscreen quad, the draw becomes a dispatch (consecutive passes share one compute encoder); anything else
// makes the proxy open the real render pass and replay what it recorded.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <time.h>
#include "compute.h"
#include "diag.h"
#include "hooks.h"
#include "log.h"
#include "p2c_kernels.h"
#include "p2c_kinds.h"
#include "passes.h"
#include "shaderid.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"  // residency sets: only called when the game uses them (macOS 15+)

#define ORIG(o) __atomic_load_n(&(o), __ATOMIC_ACQUIRE)
enum { SPLIT_AT = 64 };

// Fixed in passes_install before the first hook is published.
static bool p2c_on, merge_on;
static int split_at;  // render passes per command buffer part; 0: no splitting
static id<MTLDepthStencilState> default_ds;

typedef struct { const void *tex; NSUInteger level, slice, plane; } MergeTarget;
typedef struct { MergeTarget at[10]; } MergeSig;  // a pass's attachments: 8 colour, depth, stencil; zero where there is none

@interface BoostSplit : NSObject {
@public
    id<MTLCommandBuffer> cur;  // nil until split: the part being encoded now
    NSMutableArray *parts;     // earlier parts after the game's own buffer, committed in order
    int render_passes;  // in that part, not counting small passes run as compute
    unsigned long all_passes;  // the same in all parts
    bool committed;
    NSMutableArray *completed, *scheduled, *residency;  // blocks / residency sets the game added
    id<MTLRenderCommandEncoder> open_enc;               // a render pass the game ended, kept open for a merge
    __weak id<MTLRenderCommandEncoder> merge_enc;       // the encoder whose next endEncoding is deferred
    MergeSig open_sig;                                  // its attachments (set whenever merge_enc or open_enc is)
    id<MTLComputeCommandEncoder> cenc;                  // compute encoder holding converted passes, still open
    bool unretained;                                    // the game's buffer does not retain what it uses (parts always do)
    NSMutableArray *views;                              // then: our texture views it uses, until the GPU is done (h_commit)
    _Atomic unsigned long *cut;                         // what closed the last pass, if the next could have continued it: its count
}
@end
@implementation BoostSplit
- (void)dealloc {
    diag_add(&diag_states, -1);
    if (!committed) diag_add(&diag_cbs_open, -1);
}
@end

static const void *K_SPLIT = &K_SPLIT;
static __weak id<MTLCommandQueue> engine;
static os_unfair_lock cur_lk = OS_UNFAIR_LOCK_INIT;  // BoostSplit.cur once committed: its completion handler lets go of it
// Helpers that return objects on the game's threads return them +1 (BOOST_RETAINED), so nothing they return is left in
// an autorelease pool that may never drain.
BOOST_RETAINED static BoostSplit *state(id cb) { return objc_getAssociatedObject(cb, K_SPLIT); }
BOOST_RETAINED static id target(id cb) {
    BoostSplit *st = state(cb);
    if (!st) return cb;
    os_unfair_lock_lock(&cur_lk);
    id cur = st->cur;
    os_unfair_lock_unlock(&cur_lk);
    return cur ? cur : cb;
}

// Originals. None of the hooked methods is a new…/copy… method (all return autoreleased objects or nothing), except
// newTextureWithDescriptor: (h_newtex, BOOST_RETAINED).
static IMP o_cb, o_cb_unret, o_cb_desc;  // queue
static IMP o_commit, o_rend, o_comp, o_comp_t, o_comp_d, o_blit, o_blit_d, o_par, o_sig_ev, o_wait_ev, o_present,
    o_present_t, o_present_d, o_push, o_pop, o_use_res1, o_use_resn, o_completed, o_scheduled, o_wait_done, o_wait_sched;
static IMP o_end;     // render encoder endEncoding (merging only)
static IMP o_newtex;  // device newTextureWithDescriptor: (small passes only)

// --- queue: the game's new command buffers ---------------------------------------------------------------------------
// A Metal method's object waits for the caller's autorelease pool. The game makes a command buffer for uploads every frame,
// and a blit encoder in it, before its renderer makes the frame's pool: those never went away. So boost makes them in a
// pool of its own and holds the last few here. A new one takes the place of one whose command buffer the GPU has finished,
// else of one that is committed (Metal keeps that until the GPU has finished it), the oldest first. When none of them is
// committed, another thread may still encode with any of them: the new one is left to its own caller's pool instead, as
// without boost. The game retains its command buffers as soon as it has them, and uses a blit encoder only until it ends
// it, before the commit. Only for calls from the game's code: Metal itself makes
// command buffers on the queue, for parallel passes, that are never committed.
// A queue takes 64 command buffers that aren't finished (the game makes its queue with that default) and then makes
// -commandBuffer wait. Ones the game dropped without committing, kept here, count too: HELD must stay well below that.
enum { HELD = 16 };
typedef struct { id made; id<MTLCommandBuffer> cb; unsigned long n; } held_t;
static held_t held[HELD];
static os_unfair_lock held_lk = OS_UNFAIR_LOCK_INIT;
static void *leave_to_pool(id made) { return made ? (void *)CFAutorelease(CFBridgingRetain(made)) : NULL; }
static void *hold(id made, id<MTLCommandBuffer> cb, void *caller) {  // returns made, for a hook to return as it is: ARC would add a pool's reference
    if (!made || !compute_from_game(caller)) return leave_to_pool(made);
    static unsigned long n;
    held_t now = {made, cb, 0}, old = now;  // old goes after the lock
    int best = -1;                    // 0 not committed, 1 committed, 2 finished, 3 a free place
    held_t *h = held;
    os_unfair_lock_lock(&held_lk);
    now.n = ++n;
    for (int i = 0; i < HELD; i++) {
        const MTLCommandBufferStatus s = held[i].cb.status;
        const int k = !held[i].made ? 3 : s >= MTLCommandBufferStatusCompleted ? 2 : s >= MTLCommandBufferStatusCommitted;
        if (k > best || (k == best && held[i].n < h->n)) best = k, h = &held[i];
    }
    if (best) old = *h, *h = now;
    os_unfair_lock_unlock(&held_lk);
    (void)old;
    return best ? (__bridge void *)made : leave_to_pool(made);
}
static void *adopt(id q, id cb, void *caller) {
    if (!cb) return NULL;
    id<MTLCommandQueue> eq = engine;
    if (!eq && [[(id<MTLCommandQueue>)q label] isEqualToString:@"Engine Command Queue"]) engine = eq = q;
    if (q != eq) return leave_to_pool(cb);
    BoostSplit *st = [BoostSplit new];
    diag_add(&diag_states, 1);
    diag_add(&diag_cbs_open, 1);
    st->unretained = ![(id<MTLCommandBuffer>)cb retainedReferences];
    objc_setAssociatedObject(cb, K_SPLIT, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    diag_made(cb, MADE_CB, caller);
    return hold(cb, cb, caller);
}
static void *h_cb(id q, SEL s) {
    id cb;
    @autoreleasepool { cb = ((id (*)(id, SEL))ORIG(o_cb))(q, s); }
    return adopt(q, cb, __builtin_return_address(0));
}
static void *h_cb_unret(id q, SEL s) {
    id cb;
    @autoreleasepool { cb = ((id (*)(id, SEL))ORIG(o_cb_unret))(q, s); }
    return adopt(q, cb, __builtin_return_address(0));
}
static void *h_cb_desc(id q, SEL s, id d) {
    id cb;
    @autoreleasepool { cb = ((id (*)(id, SEL, id))ORIG(o_cb_desc))(q, s, d); }
    return adopt(q, cb, __builtin_return_address(0));
}

// --- parts, and what is still open -----------------------------------------------------------------------------------
static void end_real(id e) {  // a render encoder's own endEncoding, past the merge hook
    IMP o = ORIG(o_end);
    if (o) ((void (*)(id, SEL))o)(e, @selector(endEncoding));
    else [(id<MTLRenderCommandEncoder>)e endEncoding];
}
static void flush(BoostSplit *st) {
    if (!st) return;
    st->cut = NULL;
    if (st->cenc) {
        id<MTLComputeCommandEncoder> c = st->cenc;
        st->cenc = nil;
        [c endEncoding];
    }
    if (!st->open_enc) return;
    id<MTLRenderCommandEncoder> e = st->open_enc;
    st->open_enc = nil;
    st->merge_enc = nil;
    end_real(e);
}
// The same for a call that is no work of its own: a pass it closes may be one the next pass could have continued (h_rend).
static void flush_for(BoostSplit *st, _Atomic unsigned long *cut) {
    if (!st) return;
    cut = st->open_enc ? cut : st->cut;
    flush(st);
    st->cut = cut;
}
static void split(id cb, BoostSplit *st) {
    flush(st);
    id<MTLCommandBuffer> next = ((id (*)(id, SEL))ORIG(o_cb))([(id<MTLCommandBuffer>)cb commandQueue], @selector(commandBuffer));
    if (!next) return;
    IMP use = ORIG(o_use_res1);
    if (use)
        for (id set in st->residency) ((void (*)(id, SEL, id))use)(next, @selector(useResidencySet:), set);
    if (st->cur) {
        if (!st->parts) st->parts = [NSMutableArray array];
        [st->parts addObject:st->cur];
    }
    st->cur = next;
    st->render_passes = 0;  // the one about to open is not counted: later parts have 65
    diag_count(&diag_splits);
}
// A real render pass is about to open. Small passes run as compute don't count: the stall is the 81st render pass's,
// however many compute encoders are in between.
static void count_pass(id cb, BoostSplit *st) {
    st->all_passes++;
    if (split_at > 0 && ++st->render_passes > split_at) split(cb, st);
}

// --- small passes as compute -----------------------------------------------------------------------------------------
static id<MTLComputePipelineState> k_kind[P2C_KINDS], k_clear;
@interface BoostViews : NSObject {
@public
    id<MTLTexture> tex;
    NSMutableDictionary *views;  // level/slice -> view
    uint64_t used;               // when p2c_view was last asked for one
    NSUInteger bytes;            // the texture's size
    __unsafe_unretained BoostViews *older, *newer;  // in the order of use; p2c_views holds them
}
@end
@implementation BoostViews
@end
static NSMapTable *p2c_views;  // texture -> its BoostViews; dropped once unused for 2 s (see p2c_view)
static __unsafe_unretained BoostViews *p2c_oldest, *p2c_newest;  // of those, by last use
static unsigned long p2c_n_views;       // all of theirs
static unsigned long long p2c_n_bytes;  // and the textures' sizes
static os_unfair_lock p2c_lk = OS_UNFAIR_LOCK_INIT;
static Class p2c_render_class;
typedef struct { int32_t ox, oy; uint32_t w, h; } P2CPass;

static int p2c_kernel_of(id pso) {
    const uint64_t h = shaderid_plain_fs(pso);
    if (!h) return -1;
    for (int i = 0; i < P2C_KINDS; i++)
        if (h == p2c_kinds[i].fs) return k_kind[i] ? i : -1;
    return -1;
}
static void p2c_unlink(BoostViews *m) {
    if (m->older) m->older->newer = m->newer; else p2c_oldest = m->newer;
    if (m->newer) m->newer->older = m->older; else p2c_newest = m->older;
}
static void p2c_link(BoostViews *m) {  // as the newest
    m->older = p2c_newest;
    m->newer = nil;
    if (p2c_newest) p2c_newest->newer = m; else p2c_oldest = m;
    p2c_newest = m;
}
BOOST_RETAINED static id<MTLTexture> p2c_view(id<MTLTexture> t, NSUInteger level, NSUInteger slice) {
    if (level == 0 && slice == 0 && t.textureType == MTLTextureType2D) return t;
    os_unfair_lock_lock(&p2c_lk);
    // A view holds its parent texture, so the weak key never let go and every texture that ever had a view stayed
    // alive: GPU memory grew to ~60 GB over a play session. So each call drops the views of the textures longest unused, if
    // that is 2 s: at most two textures a call, so the work never piles up in one frame, but more than the one a call can
    // add, so what a burst leaves behind goes too.
    // Command buffers in flight hold the views they use (one without retained references: BoostSplit.views).
    id<MTLTexture> v;
    @autoreleasepool {  // what the collections autorelease must not wait for the game's pool
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        BoostViews *m;
        for (int i = 0; i < 2 && (m = p2c_oldest) && now - m->used > 2000000000ull; i++) {
            p2c_unlink(m);
            p2c_n_views -= m->views.count, p2c_n_bytes -= m->bytes;
            [p2c_views removeObjectForKey:m->tex];
        }
        m = [p2c_views objectForKey:t];
        if (m) p2c_unlink(m);
        else {
            m = [BoostViews new];
            m->tex = t;
            m->views = [NSMutableDictionary new];
            m->bytes = t.allocatedSize;
            p2c_n_bytes += m->bytes;
            [p2c_views setObject:m forKey:t];
        }
        p2c_link(m);
        m->used = now;
        NSNumber *key = @(level << 16 | slice);
        v = m->views[key];
        if (!v) {
            v = [t newTextureViewWithPixelFormat:t.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1) slices:NSMakeRange(slice, 1)];
            if (v) m->views[key] = v, p2c_n_views++;
        }
    }
    os_unfair_lock_unlock(&p2c_lk);
    return v;
}
void passes_kept(unsigned long *textures, unsigned long *views, unsigned long long *bytes) {
    os_unfair_lock_lock(&p2c_lk);
    *textures = p2c_views.count, *views = p2c_n_views, *bytes = p2c_n_bytes;
    os_unfair_lock_unlock(&p2c_lk);
}
static bool p2c_candidate(MTLRenderPassDescriptor *d) {
    MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[0];
    id<MTLTexture> t = c.texture;
    if (!t || d.colorAttachments[1].texture || d.depthAttachment.texture || d.stencilAttachment.texture) return false;
    if (c.storeAction != MTLStoreActionStore || c.resolveTexture || t.sampleCount != 1 || d.visibilityResultBuffer ||
        d.renderTargetArrayLength > 1 || d.rasterizationRateMap) return false;
    if (t.textureType != MTLTextureType2D && t.textureType != MTLTextureType2DArray) return false;
    return (t.usage & MTLTextureUsageShaderWrite) != 0;
}
// Converted passes write their results with compute: the game's small colour targets get write usage (h_newtex). Metal
// allows it on no memoryless texture and aborts on a lossy one.
BOOST_RETAINED static MTLTextureDescriptor *writable(MTLTextureDescriptor *d) {
    if (!(d.usage & MTLTextureUsageRenderTarget) || (d.usage & MTLTextureUsageShaderWrite) || d.sampleCount != 1 ||
        (d.textureType != MTLTextureType2D && d.textureType != MTLTextureType2DArray) || d.width > 1024 || d.height > 1024 ||
        d.storageMode == MTLStorageModeMemoryless || d.compressionType != MTLTextureCompressionTypeLossless) return d;
    switch (d.pixelFormat) {
        case MTLPixelFormatRG32Float: case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB: break;
        default: return d;
    }
    MTLTextureDescriptor *c = [d copy];
    c.usage |= MTLTextureUsageShaderWrite;
    return c;
}
typedef id (*newtex_fn)(id, SEL, MTLTextureDescriptor *) BOOST_RETAINED;
BOOST_RETAINED static id h_newtex(id dv, SEL s, MTLTextureDescriptor *d) {
    return ((newtex_fn)ORIG(o_newtex))(dv, s, d ? writable(d) : d);
}

// What a pass binds is recorded inside the proxy, without allocating. A pass that binds more than fits opens its real
// render pass there and then (materialize), and the rest goes straight to it.
enum { P2C_BINDS = 16, P2C_USES = 16, P2C_BYTES = 512 };
typedef struct {
    id buf;           // nil: bytes, or no buffer
    NSUInteger off, at;
    uint16_t pos, room, len;  // this slot's part of the proxy's bytes, and how much of it the last set…Bytes: used
    bool vertex, is_bytes;
} P2CBind;
typedef struct { id res; MTLResourceUsage usage; MTLRenderStages stages; } P2CUse;

@interface BoostPassProxy : NSProxy {
@public
    id cb;
    BoostSplit *st;
    MTLRenderPassDescriptor *desc;
    id real;
    bool drew, clear_first;
    int kind;
    MTLViewport vp; bool has_vp;
    MTLScissorRect sc; bool has_sc;
    id pso, dss;
    uint32_t sref; bool has_sref;
    MTLCullMode cull; bool has_cull;
    MTLWinding wind; bool has_wind;
    MTLTriangleFillMode fill; bool has_fill;
    float bias[3]; bool has_bias;
    MTLDepthClipMode clip; bool has_clip;
    P2CBind binds[P2C_BINDS]; int n_binds;  // one per stage and index, the last binding
    P2CUse uses[P2C_USES]; int n_uses;      // in the order of the calls
    uint8_t bytes[P2C_BYTES]; NSUInteger n_bytes;
    P2CPass vpass;
}
@end
@implementation BoostPassProxy
- (void)dealloc { diag_add(&diag_proxies, -1); }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
    return real ? [real methodSignatureForSelector:s] : [p2c_render_class instanceMethodSignatureForSelector:s];
}
- (BOOL)respondsToSelector:(SEL)s { return [p2c_render_class instancesRespondToSelector:s]; }
static P2CBind *p2c_find(BoostPassProxy *p, bool vertex, NSUInteger at) {
    for (int i = 0; i < p->n_binds; i++)
        if (p->binds[i].at == at && p->binds[i].vertex == vertex) return &p->binds[i];
    return NULL;
}
static P2CBind *p2c_slot(BoostPassProxy *p, bool vertex, NSUInteger at) {  // NULL: full
    P2CBind *b = p2c_find(p, vertex, at);
    if (b || p->n_binds == P2C_BINDS) return b;
    b = &p->binds[p->n_binds++];
    b->at = at;
    b->vertex = vertex;
    return b;
}
// Both false when it does not fit: the caller opens the real pass and binds there.
static bool p2c_set_buffer(BoostPassProxy *p, bool vertex, id buf, NSUInteger off, NSUInteger at) {
    P2CBind *b = p2c_slot(p, vertex, at);
    if (!b) return false;
    b->buf = buf;
    b->off = off;
    b->is_bytes = false;
    return true;
}
static bool p2c_set_bytes(BoostPassProxy *p, bool vertex, const void *src, NSUInteger n, NSUInteger at) {
    P2CBind *b = p2c_slot(p, vertex, at);
    if (!b) return false;
    if (n > b->room) {
        if (n > P2C_BYTES - p->n_bytes) return false;
        b->pos = (uint16_t)p->n_bytes;
        b->room = (uint16_t)n;
        p->n_bytes += n;
    }
    memcpy(p->bytes + b->pos, src, n);
    b->len = (uint16_t)n;
    b->buf = nil;
    b->is_bytes = true;
    return true;
}
// Open the real render pass and replay the recorded state (after a dispatch: load what it wrote).
- (void)materialize {
    if (real || !desc) return;  // no desc: the pass has ended
    flush(st);
    MTLRenderPassDescriptor *d = desc;
    if (drew) {
        d = [desc copy];
        d.colorAttachments[0].loadAction = MTLLoadActionLoad;
    }
    count_pass(cb, st);
    diag_pass(d);
    real = ((id (*)(id, SEL, id))ORIG(o_rend))(target(cb), @selector(renderCommandEncoderWithDescriptor:), d);
    id<MTLRenderCommandEncoder> e = real;
    if (has_vp) [e setViewport:vp];
    if (has_sc) [e setScissorRect:sc];
    if (pso) [e setRenderPipelineState:pso];
    if (dss) [e setDepthStencilState:dss];
    if (has_sref) [e setStencilReferenceValue:sref];
    if (has_cull) [e setCullMode:cull];
    if (has_wind) [e setFrontFacingWinding:wind];
    if (has_fill) [e setTriangleFillMode:fill];
    if (has_bias) [e setDepthBias:bias[0] slopeScale:bias[1] clamp:bias[2]];
    if (has_clip) [e setDepthClipMode:clip];
    for (int i = 0; i < n_binds; i++) {
        const P2CBind *b = &binds[i];
        if (b->is_bytes) {
            if (b->vertex) [e setVertexBytes:bytes + b->pos length:b->len atIndex:b->at];
            else [e setFragmentBytes:bytes + b->pos length:b->len atIndex:b->at];
        } else if (b->vertex) [e setVertexBuffer:b->buf offset:b->off atIndex:b->at];
        else [e setFragmentBuffer:b->buf offset:b->off atIndex:b->at];
    }
    for (int i = 0; i < n_uses; i++) [e useResource:uses[i].res usage:uses[i].usage stages:uses[i].stages];
}
- (void)forwardInvocation:(NSInvocation *)inv {
    [self materialize];
    [inv invokeWithTarget:real];
}
// Once the pass has ended (no desc) both do nothing: the game's pool may still hold the proxy, which must hold nothing.
#define FWD_OR(stmt, call) if (real) { call; return; } if (desc) { stmt; }
- (void)setViewport:(MTLViewport)v { FWD_OR((vp = v, has_vp = true), [real setViewport:v]) }
- (void)setScissorRect:(MTLScissorRect)r { FWD_OR((sc = r, has_sc = true), [real setScissorRect:r]) }
- (void)setRenderPipelineState:(id)p { FWD_OR(pso = p, [real setRenderPipelineState:p]) }
- (void)setDepthStencilState:(id)d { FWD_OR(dss = d, [real setDepthStencilState:d]) }
- (void)setStencilReferenceValue:(uint32_t)v { FWD_OR((sref = v, has_sref = true), [real setStencilReferenceValue:v]) }
- (void)setCullMode:(MTLCullMode)m { FWD_OR((cull = m, has_cull = true), [real setCullMode:m]) }
- (void)setFrontFacingWinding:(MTLWinding)w { FWD_OR((wind = w, has_wind = true), [real setFrontFacingWinding:w]) }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { FWD_OR((fill = m, has_fill = true), [real setTriangleFillMode:m]) }
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c { FWD_OR((bias[0] = b, bias[1] = s, bias[2] = c, has_bias = true), [real setDepthBias:b slopeScale:s clamp:c]) }
- (void)setDepthClipMode:(MTLDepthClipMode)m { FWD_OR((clip = m, has_clip = true), [real setDepthClipMode:m]) }
// Recorded while it fits (rec is true then), else the real pass gets it.
#define REC_OR(rec, call) if (!real && (!desc || (rec))) return; [self materialize]; call;
- (void)setVertexBuffer:(id)b offset:(NSUInteger)o atIndex:(NSUInteger)i { REC_OR(p2c_set_buffer(self, true, b, o, i), [real setVertexBuffer:b offset:o atIndex:i]) }
- (void)setVertexBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { REC_OR(p2c_set_bytes(self, true, p, n, i), [real setVertexBytes:p length:n atIndex:i]) }
- (void)setFragmentBuffer:(id)b offset:(NSUInteger)o atIndex:(NSUInteger)i { REC_OR(p2c_set_buffer(self, false, b, o, i), [real setFragmentBuffer:b offset:o atIndex:i]) }
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { REC_OR(p2c_set_bytes(self, false, p, n, i), [real setFragmentBytes:p length:n atIndex:i]) }
- (bool)recordUse:(id)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s {
    if (n_uses == P2C_USES) return false;
    uses[n_uses++] = (P2CUse){r, u, s};
    return true;
}
- (void)useResource:(id)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s { REC_OR([self recordUse:r usage:u stages:s], [real useResource:r usage:u stages:s]) }
- (void)useResource:(id)r usage:(MTLResourceUsage)u { REC_OR(([self recordUse:r usage:u stages:MTLRenderStageVertex | MTLRenderStageFragment]), [real useResource:r usage:u]) }
- (void)setLabel:(NSString *)l { if (real) [real setLabel:l]; }
- (NSString *)label { return real ? [real label] : nil; }
- (id<MTLDevice>)device { return [desc.colorAttachments[0].texture device]; }
// The draw: a dispatch when it is the fullscreen quad of a known shader, else the real pass.
- (bool)dispatch:(MTLPrimitiveType)t start:(NSUInteger)s count:(NSUInteger)n instances:(NSUInteger)inst {
    if (real || !desc) return false;
    const int kd = p2c_kernel_of(pso);
    // Buffer 2 (the kernel's arguments) bound, and not to nil or no bytes: a null argument buffer would fault the GPU.
    const P2CBind *fb = p2c_find(self, false, 2);
    if (kd < 0 || !fb || (fb->is_bytes ? !fb->len : !fb->buf) || !has_vp) return false;
    if (inst != 1 || s != 0 || !((t == MTLPrimitiveTypeTriangleStrip && n == 4) || (t == MTLPrimitiveTypeTriangle && n == 3))) return false;
    MTLRenderPassColorAttachmentDescriptor *c = desc.colorAttachments[0];
    const NSUInteger lw = MAX(c.texture.width >> c.level, 1u), lh = MAX(c.texture.height >> c.level, 1u);
    if (vp.originX < 0 || vp.originY < 0 || vp.originX != floor(vp.originX) || vp.originY != floor(vp.originY) ||
        vp.width != floor(vp.width) || vp.height != floor(vp.height) || vp.originX + vp.width > lw || vp.originY + vp.height > lh)
        return false;
    if (has_sc && (sc.x > vp.originX || sc.y > vp.originY || sc.x + sc.width < vp.originX + vp.width || sc.y + sc.height < vp.originY + vp.height))
        return false;
    const bool full = vp.originX == 0 && vp.originY == 0 && vp.width == lw && vp.height == lh;
    clear_first = !drew && c.loadAction == MTLLoadActionClear && !full;  // a second draw must not clear the first
    id<MTLTexture> out = p2c_view(c.texture, c.level, c.texture.textureType == MTLTextureType2DArray ? c.slice : 0);
    if (!out) return false;
    vpass = (P2CPass){(int32_t)vp.originX, (int32_t)vp.originY, (uint32_t)vp.width, (uint32_t)vp.height};
    kind = kd;
    [self encodeInto:out args:fb];
    if (st->unretained && !st->cur && out != c.texture) {
        if (!st->views) st->views = [NSMutableArray new];
        [st->views addObject:out];
    }
    drew = true;
    diag_count(&diag_small_passes);
    return true;
}
- (void)encodeInto:(id<MTLTexture>)out args:(const P2CBind *)fb {
    if (!st->cenc) {
        flush(st);  // compute_caller is NULL here: this encoder is ours, and compute.m leaves it serial
        st->cenc = ((id (*)(id, SEL))ORIG(o_comp))(target(cb), @selector(computeCommandEncoder));
    }
    id<MTLComputeCommandEncoder> e = st->cenc;
    if (clear_first) {
        const MTLClearColor cc = desc.colorAttachments[0].clearColor;
        const float col[4] = {(float)cc.red, (float)cc.green, (float)cc.blue, (float)cc.alpha};
        [e setComputePipelineState:k_clear];
        [e setTexture:out atIndex:0];
        [e setBytes:col length:sizeof col atIndex:0];
        [e dispatchThreads:MTLSizeMake(out.width, out.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    for (int i = 0; i < n_uses; i++) [e useResource:uses[i].res usage:MTLResourceUsageRead];
    [e setComputePipelineState:k_kind[kind]];
    if (fb->is_bytes) [e setBytes:bytes + fb->pos length:fb->len atIndex:2];
    else [e setBuffer:fb->buf offset:fb->off atIndex:2];  // never nil: dispatch checked
    [e setBytes:&vpass length:sizeof vpass atIndex:3];
    [e setTexture:out atIndex:0];
    [e dispatchThreads:MTLSizeMake(vpass.w, vpass.h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i baseInstance:(NSUInteger)b {
    if (b == 0 && [self dispatch:t start:s count:n instances:i]) return;
    [self materialize];
    [real drawPrimitives:t vertexStart:s vertexCount:n instanceCount:i baseInstance:b];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i {
    if ([self dispatch:t start:s count:n instances:i]) return;
    [self materialize];
    [real drawPrimitives:t vertexStart:s vertexCount:n instanceCount:i];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n {
    if ([self dispatch:t start:s count:n instances:1]) return;
    [self materialize];
    [real drawPrimitives:t vertexStart:s vertexCount:n];
}
- (void)endEncoding {
    if (!real && !drew) [self materialize];  // nothing converted (e.g. a clear-only pass)
    if (real) end_real(real);
    // The game's autorelease pool may keep the proxy long after the pass: let go of everything now.
    real = cb = pso = dss = nil;
    st = nil;
    desc = nil;
    for (int i = 0; i < n_binds; i++) binds[i].buf = nil;
    for (int i = 0; i < n_uses; i++) uses[i].res = nil;
    n_binds = n_uses = 0;
}
@end

// The kernels, compiled for this GPU. False (small passes stay off) if the library or the clear kernel fails; a kind
// whose kernel fails is never converted.
static bool p2c_prepare(id<MTLDevice> dv, Class render_class) {
    NSError *e = nil;
    id<MTLLibrary> lib = [dv newLibraryWithSource:@(p2c_kernel_source) options:[MTLCompileOptions new] error:&e];
    if (!lib) { boost_log("boost: small pass kernels failed to compile: %s", e.localizedDescription.UTF8String); return false; }
    for (int i = 0; i < P2C_KINDS; i++) {
        id<MTLFunction> f = [lib newFunctionWithName:@(p2c_kinds[i].kernel)];
        k_kind[i] = f ? [dv newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!k_kind[i]) boost_log("boost: small pass kernel %s failed: %s", p2c_kinds[i].kernel, f ? e.localizedDescription.UTF8String : "missing");
    }
    id<MTLFunction> f = [lib newFunctionWithName:@"p2c_clear"];
    k_clear = f ? [dv newComputePipelineStateWithFunction:f error:&e] : nil;
    if (!k_clear) { boost_log("boost: small pass kernel p2c_clear failed"); return false; }
    p2c_render_class = render_class;
    p2c_views = [NSMapTable strongToStrongObjectsMapTable];
    return true;
}

// --- render pass merging ----------------------------------------------------------------------------------------------
// The attachments of a pass that can be continued, else false: every attachment stored, nothing special about the pass.
static bool merge_sig(MTLRenderPassDescriptor *d, MergeSig *g, bool *all_load, NSUInteger *w, NSUInteger *h) {
    if (d.visibilityResultBuffer || d.rasterizationRateMap || d.renderTargetArrayLength > 1 || d.tileWidth || d.imageblockSampleLength ||
        d.threadgroupMemoryLength || d.sampleBufferAttachments[0].sampleBuffer) return false;
    memset(g, 0, sizeof *g);
    bool loads = true;
    *w = *h = 0;
    for (NSUInteger i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[i];
        if (!a.texture) continue;
        if (a.resolveTexture || a.storeAction != MTLStoreActionStore) return false;
        loads &= a.loadAction == MTLLoadActionLoad;
        g->at[i] = (MergeTarget){(__bridge void *)a.texture, a.level, a.slice, a.depthPlane};
        if (!*w) { *w = MAX(a.texture.width >> a.level, 1u); *h = MAX(a.texture.height >> a.level, 1u); }
    }
    MTLRenderPassAttachmentDescriptor *ds[2] = {d.depthAttachment, d.stencilAttachment};
    for (int i = 0; i < 2; i++) {
        if (!ds[i].texture) continue;
        if (ds[i].resolveTexture || ds[i].storeAction != MTLStoreActionStore) return false;
        loads &= ds[i].loadAction == MTLLoadActionLoad;
        g->at[8 + i] = (MergeTarget){(__bridge void *)ds[i].texture, ds[i].level, ds[i].slice, 0};
        if (!*w) { *w = MAX(ds[i].texture.width >> ds[i].level, 1u); *h = MAX(ds[i].texture.height >> ds[i].level, 1u); }
    }
    if (!*w) return false;
    *all_load = loads;
    return true;
}
// A continued pass starts like a new one: Metal's defaults for everything a new encoder resets.
static void reset_state(id<MTLRenderCommandEncoder> e, NSUInteger w, NSUInteger h) {
    [e setViewport:(MTLViewport){0, 0, (double)w, (double)h, 0, 1}];
    [e setScissorRect:(MTLScissorRect){0, 0, w, h}];
    [e setCullMode:MTLCullModeNone];
    [e setFrontFacingWinding:MTLWindingClockwise];
    [e setDepthBias:0 slopeScale:0 clamp:0];
    [e setTriangleFillMode:MTLTriangleFillModeFill];
    [e setDepthClipMode:MTLDepthClipModeClip];
    [e setStencilReferenceValue:0];
    [e setBlendColorRed:0 green:0 blue:0 alpha:0];
    if (default_ds) [e setDepthStencilState:default_ds];
}
static void h_end(id e, SEL s) {
    IMP o = ORIG(o_end);
    BoostSplit *st = state(e);
    if (st) objc_setAssociatedObject(e, K_SPLIT, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // the game may keep the encoder
    if (st && st->merge_enc == e) { st->open_enc = e; return; }  // ended later, or continued
    ((void (*)(id, SEL))o)(e, s);
}

// --- command buffer --------------------------------------------------------------------------------------------------
static id h_rend(id cb, SEL s, MTLRenderPassDescriptor *d) {
    IMP o = ORIG(o_rend);
    BoostSplit *st = state(cb);
    if (!st) { diag_pass(d); return ((id (*)(id, SEL, id))o)(cb, s, d); }
    if (p2c_on && p2c_candidate(d)) {
        if (st->open_enc) flush(st);  // a pending merge cannot continue across the proxy
        st->cut = NULL;
        BoostPassProxy *p = [BoostPassProxy alloc];
        diag_add(&diag_proxies, 1);
        p->cb = cb;
        p->st = st;
        p->desc = [d copy];
        return p;
    }
    if (st->cenc) flush(st);  // converted passes before this one: close their compute encoder
    bool all_load = false;
    NSUInteger w = 0, h = 0;
    MergeSig sig;
    const bool can_merge = merge_on && merge_sig(d, &sig, &all_load, &w, &h);
    if (st->open_enc) {
        if (can_merge && all_load && !memcmp(&sig, &st->open_sig, sizeof sig)) {  // continue the open pass
            id<MTLRenderCommandEncoder> e = st->open_enc;
            st->open_enc = nil;
            objc_setAssociatedObject(e, K_SPLIT, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            reset_state(e, w, h);
            diag_count(&diag_merged_passes);
            return e;
        }
        flush(st);
    } else if (st->cut && can_merge && all_load && !memcmp(&sig, &st->open_sig, sizeof sig)) diag_count(st->cut);
    st->cut = NULL;
    count_pass(cb, st);
    diag_pass(d);
    id e = ((id (*)(id, SEL, id))o)(target(cb), s, d);
    if (can_merge && e) {
        st->merge_enc = e;
        st->open_sig = sig;
        objc_setAssociatedObject(e, K_SPLIT, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else st->merge_enc = nil;
    return e;
}
// Compute encoders: compute.m makes the game's own ones concurrent, recognised by who called; pass the game's address on.
static id h_comp(id cb, SEL s) {
    IMP o = ORIG(o_comp);
    flush(state(cb));
    compute_caller = __builtin_return_address(0);
    id e = ((id (*)(id, SEL))o)(target(cb), s);
    compute_caller = NULL;
    return e;
}
static id h_comp_t(id cb, SEL s, MTLDispatchType t) {
    IMP o = ORIG(o_comp_t);
    flush(state(cb));
    compute_caller = __builtin_return_address(0);
    id e = ((id (*)(id, SEL, MTLDispatchType))o)(target(cb), s, t);
    compute_caller = NULL;
    return e;
}
static id h_comp_d(id cb, SEL s, id d) {
    IMP o = ORIG(o_comp_d);
    flush(state(cb));
    compute_caller = __builtin_return_address(0);
    id e = ((id (*)(id, SEL, id))o)(target(cb), s, d);
    compute_caller = NULL;
    return e;
}
static void *blit_made(BoostSplit *st, id e, id cb, void *caller) {
    if (!st) return leave_to_pool(e);
    diag_made(e, MADE_BLIT, caller);
    if (e) diag_used(e);
    return hold(e, cb, caller);
}
static void *h_blit(id cb, SEL s) {
    BoostSplit *st = state(cb);
    flush(st);
    id t = target(cb), e;
    @autoreleasepool { e = ((id (*)(id, SEL))ORIG(o_blit))(t, s); }
    return blit_made(st, e, t, __builtin_return_address(0));
}
static void *h_blit_d(id cb, SEL s, id d) {
    BoostSplit *st = state(cb);
    flush(st);
    id t = target(cb), e;
    @autoreleasepool { e = ((id (*)(id, SEL, id))ORIG(o_blit_d))(t, s, d); }
    return blit_made(st, e, t, __builtin_return_address(0));
}
static id h_par(id cb, SEL s, id d) {  // one render pass, however many encoders fill it
    IMP o = ORIG(o_par);
    BoostSplit *st = state(cb);
    diag_pass(d);
    flush(st);
    if (st) st->all_passes++;  // for the log only: it splits nothing
    return ((id (*)(id, SEL, id))o)(target(cb), s, d);
}
static void h_sig_ev(id cb, SEL s, id ev, uint64_t v) { IMP o = ORIG(o_sig_ev); flush(state(cb)); ((void (*)(id, SEL, id, uint64_t))o)(target(cb), s, ev, v); }
static void h_wait_ev(id cb, SEL s, id ev, uint64_t v) { IMP o = ORIG(o_wait_ev); flush(state(cb)); ((void (*)(id, SEL, id, uint64_t))o)(target(cb), s, ev, v); }
static void h_present(id cb, SEL s, id d) { IMP o = ORIG(o_present); flush(state(cb)); ((void (*)(id, SEL, id))o)(target(cb), s, d); }
static void h_present_t(id cb, SEL s, id d, CFTimeInterval t) { IMP o = ORIG(o_present_t); flush(state(cb)); ((void (*)(id, SEL, id, CFTimeInterval))o)(target(cb), s, d, t); }
static void h_present_d(id cb, SEL s, id d, CFTimeInterval t) { IMP o = ORIG(o_present_d); flush(state(cb)); ((void (*)(id, SEL, id, CFTimeInterval))o)(target(cb), s, d, t); }
static void h_push(id cb, SEL s, NSString *n) { IMP o = ORIG(o_push); flush_for(state(cb), &diag_cut_debug); ((void (*)(id, SEL, id))o)(target(cb), s, n); }
static void h_pop(id cb, SEL s) { IMP o = ORIG(o_pop); flush_for(state(cb), &diag_cut_debug); ((void (*)(id, SEL))o)(target(cb), s); }
static void h_wait_done(id cb, SEL s) { IMP o = ORIG(o_wait_done); flush(state(cb)); ((void (*)(id, SEL))o)(target(cb), s); }
static void h_wait_sched(id cb, SEL s) { IMP o = ORIG(o_wait_sched); flush(state(cb)); ((void (*)(id, SEL))o)(target(cb), s); }
// Residency sets go on the game's buffer, the part being encoded, and every part made later.
static void h_use_res1(id cb, SEL s, id set) {
    IMP o = ORIG(o_use_res1);
    BoostSplit *st = state(cb);
    flush_for(st, &diag_cut_residency);
    if (st && set) {
        if (!st->residency) st->residency = [NSMutableArray array];
        [st->residency addObject:set];
    }
    if (st && st->cur) ((void (*)(id, SEL, id))o)(cb, s, set);
    ((void (*)(id, SEL, id))o)(target(cb), s, set);
}
static void h_use_resn(id cb, SEL s, const id *sets, NSUInteger n) {
    IMP o = ORIG(o_use_resn);
    BoostSplit *st = state(cb);
    flush_for(st, &diag_cut_residency);
    if (st) {
        if (!st->residency) st->residency = [NSMutableArray array];
        for (NSUInteger i = 0; i < n; i++)
            if (sets[i]) [st->residency addObject:sets[i]];
    }
    if (st && st->cur) ((void (*)(id, SEL, const id *, NSUInteger))o)(cb, s, sets, n);
    ((void (*)(id, SEL, const id *, NSUInteger))o)(target(cb), s, sets, n);
}
// Handlers on the game's engine command buffers are kept until commit, then put on the last part.
static void h_completed(id cb, SEL s, MTLCommandBufferHandler b) {
    IMP o = ORIG(o_completed);
    BoostSplit *st = state(cb);
    if (!st || st->committed) { ((void (*)(id, SEL, id))o)(cb, s, b); return; }
    if (!st->completed) st->completed = [NSMutableArray array];
    [st->completed addObject:[b copy]];
}
static void h_scheduled(id cb, SEL s, MTLCommandBufferHandler b) {
    IMP o = ORIG(o_scheduled);
    BoostSplit *st = state(cb);
    if (!st || st->committed) { ((void (*)(id, SEL, id))o)(cb, s, b); return; }
    if (!st->scheduled) st->scheduled = [NSMutableArray array];
    [st->scheduled addObject:[b copy]];
}
static void h_commit(id cb, SEL s) {
    IMP commit = ORIG(o_commit);
    BoostSplit *st = state(cb);
    flush(st);
    if (!st || st->committed) { ((void (*)(id, SEL))commit)(cb, s); return; }
    IMP sched = ORIG(o_scheduled), done = ORIG(o_completed);
    id<MTLCommandBuffer> last = st->cur ? st->cur : cb, game = cb;
    for (MTLCommandBufferHandler b in st->scheduled)
        ((void (*)(id, SEL, id))sched)(last, @selector(addScheduledHandler:), st->cur ? ^(id<MTLCommandBuffer> x) { (void)x; b(game); } : b);
    for (MTLCommandBufferHandler b in st->completed)
        ((void (*)(id, SEL, id))done)(last, @selector(addCompletedHandler:), st->cur ? ^(id<MTLCommandBuffer> x) { (void)x; b(game); } : b);
    st->completed = st->scheduled = nil;
    if (st->views) {  // held by the handler until the GPU is done, however long the game keeps the command buffer
        NSMutableArray *views = st->views;
        st->views = nil;
        ((void (*)(id, SEL, id))done)(cb, @selector(addCompletedHandler:), ^(id<MTLCommandBuffer> x) { (void)x; [views removeAllObjects]; });
    }
    if (st->cur)  // the game may keep its command buffer; until the GPU is done, waiting for it means the last part
        ((void (*)(id, SEL, id))done)(last, @selector(addCompletedHandler:), ^(id<MTLCommandBuffer> x) {
            (void)x;
            os_unfair_lock_lock(&cur_lk);
            st->cur = nil;  // x holds it still
            os_unfair_lock_unlock(&cur_lk);
        });
    diag_add(&diag_cbs_open, -1);
    unsigned long most = atomic_load(&diag_most_passes);
    while (st->all_passes > most && !atomic_compare_exchange_weak(&diag_most_passes, &most, st->all_passes)) {}
    diag_used(cb);
    st->committed = true;  // handlers other hooks add while committing go straight through
    ((void (*)(id, SEL))commit)(cb, @selector(commit));
    for (id<MTLCommandBuffer> p in st->parts) ((void (*)(id, SEL))commit)(p, @selector(commit));
    if (last != cb) ((void (*)(id, SEL))commit)(last, @selector(commit));
    st->parts = st->residency = nil;
}

// --- install ---------------------------------------------------------------------------------------------------------
static bool early_on;  // the device hooks of small passes are in (written at load, before the main queue runs)

bool passes_install_early(id<MTLDevice> dv, bool small, bool merge) {
    (void)merge;  // merging needs no device hooks
    if (!small || !dv) return false;
    Class dc = [(id)dv class];
    // All or nothing: the texture method checked first; shaderid_install hooks only when all of its methods exist.
    if (!boost_has(dc, @selector(newTextureWithDescriptor:)) || !shaderid_install(dv)) return false;
    boost_swap(dc, @selector(newTextureWithDescriptor:), (IMP)h_newtex, &o_newtex);
    early_on = true;
    return true;
}

typedef struct { Class c; SEL sel; IMP hook; IMP *orig; bool optional; } hook_t;

void passes_install(id<MTLDevice> dv, Class c, bool small, bool merge) {
    if (!small && !merge) return;
    id<MTLCommandQueue> q = [dv newCommandQueue];
    Class qc = [(id)q class];
    // A throwaway render pass, before any hook: the render encoder class.
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = [dv newTextureWithDescriptor:td];
    id<MTLRenderCommandEncoder> re = rp.colorAttachments[0].texture ? [[q commandBuffer] renderCommandEncoderWithDescriptor:rp] : nil;
    Class rc = [(id)re class];
    [re endEncoding];
    if (!q || !rc) { boost_log("boost: small passes and pass merging off (no render encoder)"); return; }

    // Order: queue hooks last. Until a queue hook attaches state to a command buffer, every other hook passes straight
    // through to its own original, so none of them can reach an original that is not stored yet.
    const hook_t hooks[] = {
        {c, @selector(commit), (IMP)h_commit, &o_commit, false},
        {c, @selector(renderCommandEncoderWithDescriptor:), (IMP)h_rend, &o_rend, false},
        {c, @selector(computeCommandEncoder), (IMP)h_comp, &o_comp, false},
        {c, @selector(computeCommandEncoderWithDispatchType:), (IMP)h_comp_t, &o_comp_t, false},
        {c, @selector(computeCommandEncoderWithDescriptor:), (IMP)h_comp_d, &o_comp_d, false},
        {c, @selector(blitCommandEncoder), (IMP)h_blit, &o_blit, false},
        {c, @selector(blitCommandEncoderWithDescriptor:), (IMP)h_blit_d, &o_blit_d, false},
        {c, @selector(parallelRenderCommandEncoderWithDescriptor:), (IMP)h_par, &o_par, false},
        {c, @selector(encodeSignalEvent:value:), (IMP)h_sig_ev, &o_sig_ev, false},
        {c, @selector(encodeWaitForEvent:value:), (IMP)h_wait_ev, &o_wait_ev, false},
        {c, @selector(presentDrawable:), (IMP)h_present, &o_present, false},
        {c, @selector(presentDrawable:atTime:), (IMP)h_present_t, &o_present_t, false},
        {c, @selector(presentDrawable:afterMinimumDuration:), (IMP)h_present_d, &o_present_d, false},
        {c, @selector(pushDebugGroup:), (IMP)h_push, &o_push, false},
        {c, @selector(popDebugGroup), (IMP)h_pop, &o_pop, false},
        {c, @selector(useResidencySet:), (IMP)h_use_res1, &o_use_res1, true},  // macOS 15+: absent, the game cannot call it
        {c, @selector(useResidencySets:count:), (IMP)h_use_resn, &o_use_resn, true},
        {c, @selector(addCompletedHandler:), (IMP)h_completed, &o_completed, false},
        {c, @selector(addScheduledHandler:), (IMP)h_scheduled, &o_scheduled, false},
        {c, @selector(waitUntilCompleted), (IMP)h_wait_done, &o_wait_done, false},
        {c, @selector(waitUntilScheduled), (IMP)h_wait_sched, &o_wait_sched, false},
        {qc, @selector(commandBuffer), (IMP)h_cb, &o_cb, false},
        {qc, @selector(commandBufferWithUnretainedReferences), (IMP)h_cb_unret, &o_cb_unret, false},
        {qc, @selector(commandBufferWithDescriptor:), (IMP)h_cb_desc, &o_cb_desc, false},
    };
    const size_t n = sizeof hooks / sizeof hooks[0];
    bool ok = true;
    for (size_t i = 0; i < n; i++)
        if (!hooks[i].optional) ok &= boost_has(hooks[i].c, hooks[i].sel);
    if (!ok) { boost_log("boost: small passes and pass merging off (Metal methods missing)"); return; }
    merge = merge && boost_has(rc, @selector(endEncoding));
    small = small && early_on && p2c_prepare(dv, rc);  // its device hooks went in at load (passes_install_early)
    if (!small && !merge) return;

    p2c_on = small;
    merge_on = merge;
    split_at = merge ? SPLIT_AT : 0;
    if (merge) {
        default_ds = [dv newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
        boost_swap(rc, @selector(endEncoding), (IMP)h_end, &o_end);
    }
    for (size_t i = 0; i < n; i++)
        if (!hooks[i].optional || class_getInstanceMethod(hooks[i].c, hooks[i].sel))
            boost_swap(hooks[i].c, hooks[i].sel, hooks[i].hook, hooks[i].orig);
    if (small) boost_log("boost: small passes as compute on");
    if (merge) boost_log("boost: pass merging on (split at %d)", SPLIT_AT);
}
#pragma clang diagnostic pop
