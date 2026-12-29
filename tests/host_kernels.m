// A hardened host with the game's bundle id (built like host_compute).
//
//   host_kernels kernels  compiles the replacement kernels (src/p2c_kernels.h) on the default device: every kernel
//                         named in p2c_kinds, and p2c_clear, must exist and build a compute pipeline.
//   host_kernels passes   after the library's Metal start, encodes on a queue labelled like the game's ~100 render passes
//                         (runs that merge, an alternation that splits the command buffer at 64, small colour passes
//                         that become proxies and fall back to real passes) and checks every pixel result, that the
//                         completion handler gets this command buffer, and that it completes without error. It must pass
//                         with boost on or off. Then the small passes' bookkeeping: rebinding, passes that bind more
//                         than the proxy has room for, and texture views of a command buffer without retained references.
//                         With a second argument "early" (small passes on) or "none" (off), it first checks, before the
//                         run loop has run, that the library's device hooks are (or are not) already in: the render
//                         pipeline method is the library's, and a small colour target made right after load has write usage.
//                         With a third argument "split" (pass merging on) it expects a new part after 64 render passes.
//                         Last, that nothing the library made waits for the caller's autorelease pool or command buffer.
//   host_kernels pool     uploads on a thread without an autorelease pool, as the game's: each command buffer and blit encoder
//                         stays. With a second argument, with the library: at most 16 do, and none goes too early.
//   host_kernels health   with a library whose first sample starts after 1 s: presents frames with a known set of passes,
//                         one of them slow, keeps a known set of objects, and checks the figures in the log.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <pthread.h>
#include <unistd.h>
#import <QuartzCore/QuartzCore.h>
#include "p2c_kernels.h"
#include "p2c_kinds.h"

static int failures;
static void check(bool ok, const char *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static int kernels(id<MTLDevice> dev) {
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(p2c_kernel_source) options:[MTLCompileOptions new] error:&e];
    check(lib != nil, "p2c_kernel_source compiles");
    if (!lib) { printf("    %s\n", e.localizedDescription.UTF8String); return 1; }
    char what[200];
    for (int i = 0; i <= P2C_KINDS; i++) {
        const char *name = i < P2C_KINDS ? p2c_kinds[i].kernel : "p2c_clear";
        id<MTLFunction> f = [lib newFunctionWithName:@(name)];
        snprintf(what, sizeof what, "kernel %s exists", name);
        check(f != nil, what);
        id<MTLComputePipelineState> p = f ? [dev newComputePipelineStateWithFunction:f error:&e] : nil;
        snprintf(what, sizeof what, "kernel %s builds a compute pipeline", name);
        check(p != nil, what);
    }
    return failures ? 1 : 0;
}

static const char *shader_src =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 fs_tri(uint v [[vertex_id]]) { return float4(v == 1 ? 3.0 : -1.0, v == 2 ? 3.0 : -1.0, 0.0, 1.0); }\n"
    "fragment float4 add_color(constant float4 &c [[buffer(0)]]) { return c; }\n"
    "fragment float4 sum(constant float4 &a [[buffer(0)]], constant float4 &b [[buffer(1)]], constant float4 &c [[buffer(2)]]) { return a + b + c; }\n"
    // Stands in for the game's shader that the kernel resample_tap replaces: the same arguments and result.
    "struct TexE { ulong va; texture2d<float> t; ulong meta; };\n"
    "struct BufE { constant uint4 *p; ulong id; ulong meta; };\n"
    "struct SmpE { sampler s; ulong id; ulong meta; };\n"
    "struct Args { TexE t0; BufE b0; SmpE s0; };\n"
    "fragment float4 tap(constant Args &ab [[buffer(2)]], float4 pos [[position]]) {\n"
    "    constant float4 *cf = (constant float4 *)ab.b0.p;\n"
    "    return ab.t0.t.sample(ab.s0.s, (cf[4].xy + pos.xy) / cf[1].xy, level(cf[4].z));\n"
    "}\n";
enum { TAP_KIND = 4 };  // resample_tap in p2c_kinds

static id<MTLTexture> target(id<MTLDevice> dev, MTLPixelFormat f) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:64 height:64 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, id<MTLLibrary> lib, MTLPixelFormat f) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"fs_tri"];
    d.fragmentFunction = [lib newFunctionWithName:@"add_color"];
    d.colorAttachments[0].pixelFormat = f;
    d.colorAttachments[0].blendingEnabled = YES;  // dst + src: each pass adds 1/255
    d.colorAttachments[0].sourceRGBBlendFactor = d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    d.colorAttachments[0].destinationRGBBlendFactor = d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
    NSError *e = nil;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) printf("    pipeline: %s\n", e.localizedDescription.UTF8String);
    return p;
}
// One render pass on t: a clear to 0, or a load and one fullscreen draw adding 1/255.
static void pass(id<MTLCommandBuffer> cb, id<MTLTexture> t, id<MTLRenderPipelineState> p, bool clear) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].loadAction = clear ? MTLLoadActionClear : MTLLoadActionLoad;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!clear) {
        const float c[4] = {1 / 255.0f, 1 / 255.0f, 1 / 255.0f, 1 / 255.0f};
        [e setRenderPipelineState:p];
        [e setViewport:(MTLViewport){0, 0, 64, 64, 0, 1}];
        [e setFragmentBytes:c length:sizeof c atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
}
static bool region_is(id<MTLTexture> t, NSUInteger level, MTLRegion rg, uint8_t want) {
    static uint8_t px[64 * 64 * 4];
    const size_t n = rg.size.width * rg.size.height * 4;
    [t getBytes:px bytesPerRow:rg.size.width * 4 fromRegion:rg mipmapLevel:level];
    for (size_t i = 0; i < n; i++)
        if (px[i] != want) { printf("    byte %zu is %u, want %u\n", i, px[i], want); return false; }
    return true;
}
static bool all_pixels(id<MTLTexture> t, uint8_t want) { return region_is(t, 0, MTLRegionMake2D(0, 0, 64, 64), want); }

// Before the main queue has run: what the library installed while loading.
static void early(id<MTLDevice> dev, bool want) {
    Dl_info di;
    IMP rps = method_getImplementation(class_getInstanceMethod([(id)dev class], @selector(newRenderPipelineStateWithDescriptor:error:)));
    const bool hooked = dladdr((const void *)rps, &di) && di.dli_fname && strstr(di.dli_fname, "libpoe2boost");
    check(hooked == want, want ? "before the run loop: render pipeline hook already in" : "before the run loop: no render pipeline hook");
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    const bool writable = (t.usage & MTLTextureUsageShaderWrite) != 0;
    check(writable == want, want ? "before the run loop: small colour target gets write usage" : "before the run loop: target usage untouched");
    d.storageMode = MTLStorageModeMemoryless;
    d.usage = MTLTextureUsageRenderTarget;
    t = [dev newTextureWithDescriptor:d];
    check(t && t.usage == MTLTextureUsageRenderTarget, "a memoryless target keeps its usage");
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.compressionType = MTLTextureCompressionTypeLossy;
    t = [dev newTextureWithDescriptor:d];
    check(t && t.usage == d.usage && t.compressionType == MTLTextureCompressionTypeLossy, "a lossy target keeps its usage and compression");
}

// --- the small passes' bookkeeping ------------------------------------------------------------------------------------
// What reaches Metal: the useResource calls, in order, and the texture views made.
static struct { void *r; MTLResourceUsage u; MTLRenderStages g; } seen[64];
static int n_seen, seen_compute, n_views;
static __weak id last_view;
static IMP o_use_r, o_use_c, o_view;
static void see(id r, MTLResourceUsage u, MTLRenderStages g) { if (n_seen < 64) { seen[n_seen].r = (__bridge void *)r; seen[n_seen].u = u; seen[n_seen].g = g; } n_seen++; }
static void w_use_r(id e, SEL s, id r, MTLResourceUsage u, MTLRenderStages g) { see(r, u, g); ((void (*)(id, SEL, id, MTLResourceUsage, MTLRenderStages))o_use_r)(e, s, r, u, g); }
static void w_use_c(id e, SEL s, id r, MTLResourceUsage u) { see(r, u, 0); seen_compute++; ((void (*)(id, SEL, id, MTLResourceUsage))o_use_c)(e, s, r, u); }
typedef id (*view_fn)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) __attribute__((ns_returns_retained));
__attribute__((ns_returns_retained)) static id w_view(id t, SEL s, MTLPixelFormat f, MTLTextureType y, NSRange l, NSRange c) {
    id v = ((view_fn)o_view)(t, s, f, y, l, c);
    last_view = v;
    n_views++;
    return v;
}
static void watch(id<MTLDevice> dev, id<MTLTexture> t) {
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];  // thrown away: only for the encoders' classes
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    o_use_r = method_setImplementation(class_getInstanceMethod([(id)re class], @selector(useResource:usage:stages:)), (IMP)w_use_r);
    [re endEncoding];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    o_use_c = method_setImplementation(class_getInstanceMethod([(id)ce class], @selector(useResource:usage:)), (IMP)w_use_c);
    [ce endEncoding];
    o_view = method_setImplementation(class_getInstanceMethod([(id)t class], @selector(newTextureViewWithPixelFormat:textureType:levels:slices:)), (IMP)w_view);
}
// Makes the library take pipeline p for one that runs the game's shader. The library keeps the shader's id on the
// pipeline as an associated object; its keys are pointers in its data that hold their own address.
static void pose_as(id p, uint64_t fs) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (!strstr(_dyld_get_image_name(i), "libpoe2boost")) continue;
        unsigned long n = 0;
        void **d = (void **)(void *)getsectiondata((const struct mach_header_64 *)(const void *)_dyld_get_image_header(i), "__DATA", "__data", &n);
        for (size_t k = 0; d && k < n / sizeof *d; k++)
            if (d[k] == &d[k]) objc_setAssociatedObject(p, d[k], @(fs), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

typedef struct { uint64_t va; MTLResourceID tex; uint64_t m0, cb, m1, m2; MTLResourceID smp; uint64_t m3, m4; } args_t;
typedef void (^bind_t)(id<MTLRenderCommandEncoder> e);
static id<MTLRenderCommandEncoder> post(id<MTLCommandBuffer> cb, id<MTLTexture> t, NSUInteger level, id<MTLRenderPipelineState> p, bind_t bind) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].level = level;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:p];
    [e setViewport:(MTLViewport){0, 0, (double)(t.width >> level), (double)(t.height >> level), 0, 1}];
    bind(e);
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    return e;
}

// --- when it splits a command buffer --------------------------------------------------------------------------------
// The command buffers that reach Metal's own commit: the game's, and the parts the library made of it.
static __weak id parts[8];
static int n_parts;
static IMP o_commit;
static void w_commit(id cb, SEL s) { if (n_parts < 8) parts[n_parts] = cb; n_parts++; ((void (*)(id, SEL))o_commit)(cb, s); }
static id state_of(id o) {  // the library's state on a command buffer or an encoder
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (!strstr(_dyld_get_image_name(i), "libpoe2boost")) continue;
        unsigned long n = 0;
        void **d = (void **)(void *)getsectiondata((const struct mach_header_64 *)(const void *)_dyld_get_image_header(i), "__DATA", "__data", &n);
        for (size_t k = 0; d && k < n / sizeof *d; k++)
            if (d[k] == &d[k]) {
                id st = objc_getAssociatedObject(o, d[k]);
                if ([NSStringFromClass([st class]) isEqualToString:@"BoostSplit"]) return st;
            }
    }
    return nil;
}
static bool splits;  // pass merging is on: the third argument says so
static void parallel_pass(id<MTLCommandBuffer> cb, id<MTLTexture> t) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLParallelRenderCommandEncoder> e = [cb parallelRenderCommandEncoderWithDescriptor:rp];
    [[e renderCommandEncoder] endEncoding];
    [e endEncoding];
}
// The parts of a command buffer with n real render passes that can't merge, with one small pass of pipeline p before each
// of the first `small` and a parallel one after each of the first `par`.
static int count_parts(id<MTLCommandQueue> q, id<MTLTexture> __strong *t, int n, int small, int par, id<MTLRenderPipelineState> p, id<MTLTexture> out, bind_t bind) {
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        for (int i = 0; i < n || i < small || i < par; i++) {
            if (i < small) post(cb, out, 0, p, bind);
            if (i < n) pass(cb, t[i & 1], nil, true);
            if (i < par) parallel_pass(cb, t[i & 1]);
        }
        n_parts = 0;
        [cb commit];
        [cb waitUntilCompleted];
        return cb.error ? -1 : n_parts;
    }
}
static void parts_of(id<MTLCommandQueue> q, id<MTLTexture> __strong *t, int n, int small, id<MTLRenderPipelineState> p, id<MTLTexture> out, bind_t bind, int want, const char *what) {
    if (!splits) want = 1;
    const int got = count_parts(q, t, n, small, 0, p, out, bind);
    check(got == want, what);
    if (got != want) printf("    %d parts, want %d\n", got, want);
}
// The parts ecd5668 made, which counted small passes too: 64 passes in the first and 65 in each later one. Checked by running
// this program against a build of it with EXACT set.
static int parts_before(int n) { return n <= 64 ? 1 : 1 + n / 65; }
static void never_more_parts(id<MTLCommandQueue> q, id<MTLTexture> __strong *t, int small, int par, id<MTLRenderPipelineState> p, id<MTLTexture> out, bind_t bind, const char *what) {
    int over = 0, other = 0;
    for (int n = 0; n <= 200; n++) {
        const int got = count_parts(q, t, n, small, par, p, out, bind), before = splits ? parts_before(n + small) : 1;
        if ((got < 1 || got > before) && !over++) printf("    %d real passes: %d parts, ecd5668 %d\n", n, got, before);
        if (got != before && !other++ && getenv("EXACT")) printf("    %d real passes: %d parts, not %d\n", n, got, before);
    }
    check(!over && !(other && getenv("EXACT")), what);
}

static void bookkeeping(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLLibrary> lib, id<MTLRenderPipelineState> add) {
    id<MTLTexture> in[3], out[7];
    for (int i = 0; i < 7; i++) out[i] = target(dev, MTLPixelFormatRGBA8Unorm);
    const bool small = (out[0].usage & MTLTextureUsageShaderWrite) != 0;  // small passes on: the library added it
    watch(dev, out[0]);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"fs_tri"];
    pd.fragmentFunction = [lib newFunctionWithName:@"tap"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    NSError *err = nil;
    id<MTLRenderPipelineState> tap = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    check(tap != nil, "stand-in for a post shader builds");
    if (!tap) { printf("    %s\n", err.localizedDescription.UTF8String); return; }
    pose_as(tap, p2c_kinds[TAP_KIND].fs);
    pd.fragmentFunction = [lib newFunctionWithName:@"sum"];
    id<MTLRenderPipelineState> sum = [dev newRenderPipelineStateWithDescriptor:pd error:&err];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
    const float consts[20] = {[4] = 64, [5] = 64};
    id<MTLBuffer> cbuf = [dev newBufferWithBytes:consts length:sizeof consts options:0], ab = [dev newBufferWithLength:1024 options:0];
    args_t arg[3];
    for (int i = 0; i < 3; i++) {  // inputs filled with 10, 20 and 30
        in[i] = target(dev, MTLPixelFormatRGBA8Unorm);
        uint8_t px[64 * 64 * 4];
        memset(px, 10 * (i + 1), sizeof px);
        [in[i] replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:px bytesPerRow:64 * 4];
        arg[i] = (args_t){.tex = in[i].gpuResourceID, .cb = cbuf.gpuAddress, .smp = smp.gpuResourceID};
        memcpy((char *)ab.contents + 256 * i, &arg[i], sizeof arg[i]);
    }
    const args_t *a = arg;
    id<MTLTexture> __strong *t = in;
    bind_t use = ^(id<MTLRenderCommandEncoder> e) {
        for (int i = 0; i < 3; i++) [e useResource:t[i] usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [e useResource:cbuf usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    };
    const float c4[4] = {4 / 255.0f, 4 / 255.0f, 4 / 255.0f, 4 / 255.0f}, c7[4] = {7 / 255.0f, 7 / 255.0f, 7 / 255.0f, 7 / 255.0f};
    const float *pc7 = c7;
    id<MTLBuffer> b4 = [dev newBufferWithBytes:c4 length:sizeof c4 options:0], junk = [dev newBufferWithLength:1024 options:0];

    id<MTLCommandBuffer> cb = [q commandBuffer];
    // The last binding of an index counts, whether buffer or bytes.
    n_seen = seen_compute = 0;
    post(cb, out[0], 0, tap, ^(id<MTLRenderCommandEncoder> e) {
        use(e);
        [e setFragmentBytes:&a[0] length:sizeof a[0] atIndex:2];
        [e setFragmentBuffer:ab offset:256 atIndex:2];
        [e setFragmentBytes:&a[2] length:sizeof a[2] atIndex:2];
    });
    post(cb, out[1], 0, tap, ^(id<MTLRenderCommandEncoder> e) {
        use(e);
        [e setFragmentBytes:&a[0] length:sizeof a[0] atIndex:2];
        [e setFragmentBuffer:ab offset:0 atIndex:2];
        [e setFragmentBuffer:ab offset:256 atIndex:2];
    });
    check(small ? seen_compute == 8 : !seen_compute, small ? "passes with a known shader run as compute" : "passes stay render passes");
    post(cb, out[2], 0, add, ^(id<MTLRenderCommandEncoder> e) {
        [e setFragmentBytes:pc7 length:16 atIndex:0];
        [e setVertexBuffer:junk offset:0 atIndex:0];  // the other stage's index 0
        [e setFragmentBuffer:b4 offset:0 atIndex:0];
    });
    // More than the proxy has room for. The result is the sum of a buffer and bytes bound first and a last binding.
    bind_t start = ^(id<MTLRenderCommandEncoder> e) {
        [e setFragmentBuffer:b4 offset:0 atIndex:0];
        [e setFragmentBytes:pc7 length:16 atIndex:1];
    };
    post(cb, out[3], 0, sum, ^(id<MTLRenderCommandEncoder> e) {
        start(e);
        for (NSUInteger i = 2; i < 31; i++) [e setFragmentBuffer:junk offset:0 atIndex:i];
        for (NSUInteger i = 0; i < 31; i++) [e setVertexBuffer:junk offset:0 atIndex:i];
        [e setFragmentBuffer:b4 offset:0 atIndex:2];
    });
    post(cb, out[4], 0, sum, ^(id<MTLRenderCommandEncoder> e) {
        start(e);
        for (NSUInteger i = 2; i < 5; i++) [e setFragmentBytes:junk.contents length:1000 atIndex:i];
        for (NSUInteger i = 5; i < 31; i++) [e setFragmentBytes:junk.contents length:60 atIndex:i];
        [e setFragmentBytes:pc7 length:16 atIndex:2];
    });
    NSMutableArray<id<MTLResource>> *many = [NSMutableArray new];
    for (int i = 0; i < 40; i++) [many addObject:[dev newBufferWithLength:16 options:0]];
    // Usage and stages differ from call to call.
    MTLResourceUsage (^usage)(NSUInteger) = ^(NSUInteger i) { return i & 1 ? MTLResourceUsageRead | MTLResourceUsageWrite : MTLResourceUsageRead; };
    MTLRenderStages (^stages)(NSUInteger) = ^(NSUInteger i) { return i % 3 ? MTLRenderStageFragment : MTLRenderStageVertex; };
    n_seen = 0;
    post(cb, out[5], 0, sum, ^(id<MTLRenderCommandEncoder> e) {
        start(e);
        for (NSUInteger i = 0; i < 40; i++) [e useResource:many[i] usage:usage(i) stages:stages(i)];
        [e setFragmentBuffer:b4 offset:0 atIndex:2];
    });
    bool order = n_seen == 40;
    for (NSUInteger i = 0; order && i < 40; i++) order = seen[i].r == (__bridge void *)many[i] && seen[i].u == usage(i) && seen[i].g == stages(i);
    check(order, "40 useResource calls all reach Metal, in order, with their usage and stages");
    // A pass already converted, which then binds too much and draws again into its left half.
    post(cb, out[6], 0, tap, ^(id<MTLRenderCommandEncoder> e) {
        use(e);
        start(e);
        [e setFragmentBuffer:ab offset:0 atIndex:2];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        for (id<MTLResource> r in many) [e useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [e setScissorRect:(MTLScissorRect){0, 0, 32, 64}];
        [e setRenderPipelineState:sum];
        [e setFragmentBuffer:b4 offset:0 atIndex:2];
    });
    // No bytes at all for the kernel's arguments: a real pass. Never committed, as the shader has no arguments either.
    n_seen = seen_compute = 0;
    post([q commandBuffer], out[0], 0, tap, ^(id<MTLRenderCommandEncoder> e) {
        use(e);
        [e setFragmentBytes:a length:0 atIndex:2];
    });
    check(n_seen == 4 && !seen_compute, "zero-length arguments: a real pass");
    // An ended pass that the caller (or its autorelease pool) still holds.
    __weak id bound;
    id<MTLRenderCommandEncoder> held;
    @autoreleasepool {
        id<MTLBuffer> b = [dev newBufferWithLength:16 options:0];
        bound = b;
        id<MTLTexture> scratch = target(dev, MTLPixelFormatRGBA8Unorm);
        held = post(cb, scratch, 0, tap, ^(id<MTLRenderCommandEncoder> e) {
            use(e);
            [e setFragmentBuffer:ab offset:0 atIndex:2];
            [e setVertexBuffer:bound offset:0 atIndex:5];
        });
    }
    if (small) {
        check(held && !bound, "an ended pass holds nothing it was given");
        n_seen = 0;
        @autoreleasepool {
            id b = [dev newBufferWithLength:16 options:0];  // stands in for the states too: the proxy would only keep them
            bound = b;
            [held endEncoding];  // first: it lets go of everything
            [held setViewport:(MTLViewport){0, 0, 64, 64, 0, 1}];
            [held setRenderPipelineState:b];
            [held setDepthStencilState:b];
            [held setVertexBuffer:b offset:0 atIndex:0];
            [held setFragmentBuffer:b offset:0 atIndex:2];
            [held setFragmentBytes:a length:sizeof *a atIndex:3];
            [held useResource:b usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
            [held setBlendColorRed:0 green:0 blue:0 alpha:0];  // one the proxy forwards
            [held drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        check(!bound && !n_seen, "nor anything it is given after its end");
    }
    [cb commit];
    [cb waitUntilCompleted];
    check(cb.status == MTLCommandBufferStatusCompleted && !cb.error, "bookkeeping passes completed without error");
    check(all_pixels(out[0], 30), "bytes, buffer, bytes at one index: the last bytes");
    check(all_pixels(out[1], 20), "bytes, buffer, buffer at one index: the last buffer and offset");
    check(all_pixels(out[2], 4), "same in a real pass, stages apart");
    check(all_pixels(out[3], 15), "more buffers than fit");
    check(all_pixels(out[4], 18), "more bytes than fit");
    check(all_pixels(out[5], 15), "more resources than fit");
    check(region_is(out[6], 0, MTLRegionMake2D(0, 0, 32, 64), 15) && region_is(out[6], 0, MTLRegionMake2D(32, 0, 32, 64), 10),
          "more than fits after a converted draw: that draw is kept");

    // Only real render passes count towards a split.
    id<MTLTexture> t2[2] = {target(dev, MTLPixelFormatBGRA8Unorm), target(dev, MTLPixelFormatBGRA8Unorm)};
    bind_t args0 = ^(id<MTLRenderCommandEncoder> e) { use(e); [e setFragmentBuffer:ab offset:0 atIndex:2]; };
    parts_of(q, t2, 64, 0, nil, nil, nil, 1, "64 render passes: one command buffer");
    parts_of(q, t2, 65, 0, nil, nil, nil, 2, "65: two");
    parts_of(q, t2, 129, 0, nil, nil, nil, 2, "129: two");
    parts_of(q, t2, 130, 0, nil, nil, nil, 3, "130: three");
    if (small) parts_of(q, t2, 64, 76, tap, out[0], args0, 1, "64 and 76 small ones run as compute: one");
    if (small) parts_of(q, t2, 65, 76, tap, out[0], args0, 2, "65 and 76 small ones run as compute: two");
    parts_of(q, t2, 1, 64, sum, out[0], start, 2, "one and 64 small ones that stay render passes: two");

    never_more_parts(q, t2, 0, 0, nil, nil, nil, "0 to 200 render passes: never more parts than ecd5668");
    never_more_parts(q, t2, 0, 70, nil, nil, nil, "with 70 parallel ones: the same");
    if (small) never_more_parts(q, t2, 76, 0, tap, out[0], args0, "with 76 small ones: the same");

    // A mip level is written through a view the library makes and forgets once unused for 2 s. A command buffer without retained
    // references does not keep it, so the library has to, until the GPU is done (held up here by an event), and no longer.
    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:YES];
    md.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    md.storageMode = MTLStorageModeShared;
    id<MTLTexture> mip[2] = {[dev newTextureWithDescriptor:md], [dev newTextureWithDescriptor:md]};
    id<MTLSharedEvent> go = [dev newSharedEvent];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block bool failed = false;
    bind_t first = ^(id<MTLRenderCommandEncoder> e) { use(e); [e setFragmentBuffer:ab offset:0 atIndex:2]; };
    __weak id view;
    last_view = nil;
    NS_VALID_UNTIL_END_OF_SCOPE id<MTLCommandBuffer> u;  // held past the last check: the view must not need its release
    @autoreleasepool {
        u = [q commandBufferWithUnretainedReferences];
        [u encodeWaitForEvent:go value:1];
        post(u, mip[0], 1, tap, first);
        view = last_view;
        [u addCompletedHandler:^(id<MTLCommandBuffer> x) { failed = x.error != nil; dispatch_semaphore_signal(done); }];
        [u commit];
    }
    if (small) {
        check(view != nil, "a mip level is written through a view");
        usleep(2100000);
    }
    @autoreleasepool {
        id<MTLCommandBuffer> next = [q commandBuffer];
        post(next, mip[1], 1, tap, first);  // the library drops its view of mip[0] here
        if (small) check(view != nil, "unretained references: the view outlives the cache while the GPU needs it");
        [next commit];
    }
    go.signaledValue = 1;
    check(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) && !failed, "unretained references: completed without error");
    check(region_is(mip[0], 1, MTLRegionMake2D(0, 0, 32, 32), 10), "unretained references: the mip level is right");
    for (int i = 0; small && view && i < 100; i++) usleep(10000);
    if (small) check(!view, "and the view is gone once the GPU is done, the command buffer still held");

    // Textures the caller drops, while the library is only asked for the view of another. No autorelease pool around the
    // later passes: the game's threads may never drain theirs, so nothing may wait for it.
    if (!small) return;
    enum { DROPPED = 8 };
    __weak id gone[DROPPED];
    @autoreleasepool {
        id<MTLCommandBuffer> last = [q commandBuffer];
        for (int i = 0; i < DROPPED; i++) {
            id<MTLTexture> x = [dev newTextureWithDescriptor:md];
            gone[i] = x;
            post(last, x, 1, tap, first);
        }
        [last commit];
        [last waitUntilCompleted];
    }
    int left = DROPPED, most = 0;
    n_views = 0;
    for (int i = 0; i < 150; i++) {  // 3 s
        id<MTLCommandBuffer> c = [q commandBuffer];
        post(c, mip[1], 1, tap, first);
        [c commit];
        int now = 0;
        for (int k = 0; k < DROPPED; k++) now += gone[k] != nil;
        most = MAX(most, left - now);
        left = now;
        usleep(20000);
    }
    check(!left, "dropped textures are released within 3 s");
    check(most <= 2, "at most two of them per pass");
    check(!n_views, "a view in use is not made again");

    // A burst, then a new texture now and then: down to those of the last 2 s, no longer the burst's size.
    enum { BURST = 200, SLOW = 350 };
    static __weak id some[BURST + SLOW];
    CFAbsoluteTime at[BURST + SLOW];
    for (int i = 0; i < BURST + SLOW; i++) @autoreleasepool {
        id<MTLTexture> x = [dev newTextureWithDescriptor:md];
        some[i] = x;
        id<MTLCommandBuffer> c = [q commandBuffer];
        post(c, x, 1, tap, first);
        [c commit];
        [c waitUntilCompleted];
        at[i] = CFAbsoluteTimeGetCurrent();
        if (i >= BURST) usleep(20000);  // over 7 s
    }
    int kept = 0, recent = 0;
    for (int i = 0; i < BURST + SLOW; i++) kept += some[i] != nil, recent += at[i] > at[BURST + SLOW - 1] - 2.2;
    check(kept <= recent && recent < 150, "a burst of 200, then a new texture every 20 ms: only those of the last 2 s are kept");
    if (kept > recent) printf("    %d kept, %d in the last 2.2 s\n", kept, recent);

    // Every pass on a texture never seen before, as after a level change: the views of the last 2 s are kept, no more.
    enum { FRESH = 1100 };
    static __weak id fresh[FRESH];
    CFAbsoluteTime when[FRESH];
    for (int i = 0; i < FRESH; i++) @autoreleasepool {  // over 5.5 s
        id<MTLTexture> x = [dev newTextureWithDescriptor:md];
        fresh[i] = x;
        id<MTLCommandBuffer> c = [q commandBuffer];
        post(c, x, 1, tap, first);
        [c commit];
        [c waitUntilCompleted];
        when[i] = CFAbsoluteTimeGetCurrent();
        usleep(5000);
    }
    kept = recent = 0;
    for (int i = 0; i < FRESH; i++) kept += fresh[i] != nil, recent += when[i] > when[FRESH - 1] - 2.2;
    check(kept <= recent && recent < FRESH / 2, "a new texture every pass: only those of the last 2 s are kept");
    if (kept > recent) printf("    %d of %d kept, %d in the last 2.2 s\n", kept, FRESH, recent);
}

// --- what the library keeps -----------------------------------------------------------------------------------------
// On a thread whose autorelease pool never drains, as the game's render threads: nothing the library makes may wait for
// it. The command buffer and an encoder are held on purpose, as such a pool would.
static void retention(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    id<MTLTexture> t[2] = {target(dev, MTLPixelFormatBGRA8Unorm), target(dev, MTLPixelFormatBGRA8Unorm)};
    __weak id set = nil, seen_done = nil, seen_sched = nil;
    id<MTLSharedEvent> go = [dev newSharedEvent];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (@available(macOS 15, *)) {
        id<MTLResidencySet> r = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        [cb useResidencySet:r];
        set = r;
    }
    for (int i = 0; i < 131; i++) pass(cb, t[i & 1], nil, true);  // three parts
    [cb encodeWaitForEvent:go value:1];
    @autoreleasepool {  // the blocks' own
        NSObject *a = [NSObject new], *b = [NSObject new];
        seen_done = a, seen_sched = b;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> x) { (void)x; (void)a; }];
        [cb addScheduledHandler:^(id<MTLCommandBuffer> x) { (void)x; (void)b; }];
    }
    n_parts = 0;
    [cb commit];
    check(n_parts == (splits ? 3 : 1), splits ? "131 passes: three parts" : "131 passes: one command buffer");
    __block double waited = 0;
    const CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_semaphore_t back = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        [cb waitUntilCompleted];
        waited = CFAbsoluteTimeGetCurrent() - t0;
        dispatch_semaphore_signal(back);
    });
    usleep(200000);
    go.signaledValue = 1;
    dispatch_semaphore_wait(back, DISPATCH_TIME_FOREVER);
    check(waited >= 0.2, "waitUntilCompleted after commit waits for the last part");
    if (splits) for (int i = 0; i < 100 && (parts[1] || parts[2]); i++) usleep(10000);  // the completion handlers
    [cb waitUntilCompleted];
    [cb waitUntilScheduled];
    check(cb.status == MTLCommandBufferStatusCompleted && !cb.error, "and again once done; the status and error are the command buffer's");
    if (splits) {
        check(!parts[1] && !parts[2], "the parts are gone once the GPU is done, the command buffer still held");
        if (@available(macOS 15, *)) check(!set, "and so is the residency set");
    }
    for (int i = 0; i < 100 && (seen_done || seen_sched); i++) usleep(10000);
    check(!seen_done && !seen_sched, "and so are the handlers");

    __weak id state;
    NS_VALID_UNTIL_END_OF_SCOPE id<MTLRenderCommandEncoder> enc;
    @autoreleasepool {
        id<MTLCommandBuffer> c = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = t[0];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        enc = [c renderCommandEncoderWithDescriptor:rp];
        state = state_of(c);
        if (splits) check(state && state_of(enc) == state, "the encoder of a pass that can be continued has the library's state");
        [enc endEncoding];
        [c commit];
        [c waitUntilCompleted];
    }
    if (splits) check(!state_of(enc), "not once it has ended, still held");
}

static int passes(id<MTLDevice> dev, const char *expect) {
    if (expect) early(dev, !strcmp(expect, "early"));
    Class cc = [(id)[[dev newCommandQueue] commandBuffer] class];  // before the library's hooks: these sit under them
    o_commit = method_setImplementation(class_getInstanceMethod(cc, @selector(commit)), (IMP)w_commit);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);  // the library starts its Metal work on the main queue
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(shader_src) options:nil error:&e];
    if (!lib) { printf("    library: %s\n", e.localizedDescription.UTF8String); return 3; }
    // BGRA8 targets are never converted (wrong format), so they take the merge path; the RGBA8 one is a small colour
    // target that becomes a proxy pass and, its shader being unknown, falls back to a real pass.
    id<MTLTexture> a = target(dev, MTLPixelFormatBGRA8Unorm), b = target(dev, MTLPixelFormatBGRA8Unorm), c = target(dev, MTLPixelFormatRGBA8Unorm);
    id<MTLRenderPipelineState> pb = pipeline(dev, lib, MTLPixelFormatBGRA8Unorm), pc = pipeline(dev, lib, MTLPixelFormatRGBA8Unorm);
    if (!a || !b || !c || !pb || !pc) return 3;
    id<MTLCommandQueue> q = [dev newCommandQueue];
    q.label = @"Engine Command Queue";
    id<MTLCommandBuffer> cb = [q commandBuffer];
    pass(cb, a, pb, true);
    for (int i = 0; i < 30; i++) pass(cb, a, pb, false);  // same attachments, all loads: merged
    pass(cb, b, pb, true);
    for (int i = 0; i < 80; i++) pass(cb, i & 1 ? b : a, pb, false);  // alternating: > 64 render passes, split
    pass(cb, c, pc, true);
    for (int i = 0; i < 9; i++) pass(cb, c, pc, false);
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl endEncoding];
    __block id<MTLCommandBuffer> got = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> x) { got = x; dispatch_semaphore_signal(done); }];
    [cb commit];
    [cb waitUntilCompleted];
    const bool handled = !dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    check(handled && got == cb, "completion handler called with the game's command buffer");
    check(cb.status == MTLCommandBufferStatusCompleted && !cb.error, "command buffer completed without error");
    check(all_pixels(a, 70), "merged and split passes on target A: 70 draws");
    check(all_pixels(b, 40), "split passes on target B: 40 draws");
    check(all_pixels(c, 9), "small colour passes (proxy fallback): 9 draws");
    bookkeeping(dev, q, lib, pc);
    dispatch_semaphore_t ended = dispatch_semaphore_create(0);
    [NSThread detachNewThreadWithBlock:^{ @autoreleasepool { retention(dev, q); dispatch_semaphore_signal(ended); } }];
    dispatch_semaphore_wait(ended, DISPATCH_TIME_FOREVER);
    return failures ? 1 : 0;
}

// --- the log's figures ------------------------------------------------------------------------------------------------
static id<MTLRenderPipelineState> tap_pipeline(id<MTLDevice> dev, id<MTLLibrary> lib) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"fs_tri"];
    pd.fragmentFunction = [lib newFunctionWithName:@"tap"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    return [dev newRenderPipelineStateWithDescriptor:pd error:nil];
}
static void load_pass(id<MTLCommandBuffer> cb, id<MTLTexture> t, NSUInteger level) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].level = level;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
}
// The game's upload thread: no autorelease pool, and Metal called as the game's C++ does, through objc_msgSend, which leaves
// each returned object to a pool. It retains a command buffer at once and uses a blit encoder until it ends it.
static _Atomic long live[3];  // command buffers, blit encoders, command buffers not retained
@interface Gone : NSObject { @public int kind; } @end
@implementation Gone
- (void)dealloc { live[kind]--; }
@end
static void count_gone(void *o, int kind) {
    static const void *key = &key;
    Gone *g = [Gone new];
    g->kind = kind;
    live[kind]++;
    objc_setAssociatedObject((__bridge id)o, key, g, OBJC_ASSOCIATION_RETAIN);
}
#define SEND(type, ...) ((type (*)(void *, SEL, ##__VA_ARGS__))objc_msgSend)
enum { UPLOADS = 2000, IN_FLIGHT = 3, DROPPED = 200 };
typedef struct { void *queue, *src, *dst; long after[2]; double mb; } upload_t;
static _Atomic int finished, handled, wrong;  // buffers let go of, completion handlers run, buffers that weren't as they should be
static double footprint_mb(void) {
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint / 1048576.0 : 0;
}
static void *upload_buffer(void *queue, int how) {
    void *cb = NULL;
    if (how == 2) {
        void *d = SEND(void *)(SEND(void *)((__bridge void *)[MTLCommandBufferDescriptor class], @selector(alloc)), @selector(init));
        SEND(void, bool)(d, @selector(setRetainedReferences:), true);
        cb = SEND(void *, void *)(queue, @selector(commandBufferWithDescriptor:), d);
        CFRelease(d);
    } else cb = SEND(void *)(queue, how ? @selector(commandBufferWithUnretainedReferences) : @selector(commandBuffer));
    CFRetain(cb);
    count_gone(cb, 0);
    return cb;
}
static void commit(void *cb) {
    SEND(void, void (^)(void *))(cb, @selector(addCompletedHandler:), ^(void *done) {
        handled++;
        if (done != cb) wrong++;
    });
    SEND(void)(cb, @selector(commit));
}
static void let_go(void *cb) {  // on any thread: the game asks a finished one its status and times, then releases it
    SEND(void)(cb, @selector(waitUntilCompleted));
    if (SEND(NSUInteger)(cb, @selector(status)) != MTLCommandBufferStatusCompleted || !(SEND(double)(cb, @selector(GPUEndTime)) > 0)) wrong++;
    CFRelease(cb);
    finished++;
}
static void *upload_thread(void *arg) {
    upload_t *u = arg;
    void *flying[IN_FLIGHT] = {0};
    dispatch_queue_t releaser = dispatch_queue_create("release", NULL);
    for (int i = 0; i < UPLOADS + IN_FLIGHT; i++) {
        void **slot = &flying[i % IN_FLIGHT];
        if (*slot) {
            SEND(void)(*slot, @selector(waitUntilCompleted));
            dispatch_async_f(releaser, *slot, let_go);
            *slot = NULL;
        }
        if (i == UPLOADS / 5) u->mb = footprint_mb();
        if (i >= UPLOADS) continue;
        void *cb = *slot = upload_buffer(u->queue, i % 3);
        void *e = SEND(void *)(cb, @selector(blitCommandEncoder));
        count_gone(e, 1);
        SEND(void, void *, NSUInteger, void *, NSUInteger, NSUInteger)
            (e, @selector(copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:), u->src, 0, u->dst, 0, 4096);
        SEND(void)(e, @selector(endEncoding));
        commit(cb);
    }
    dispatch_sync(releaser, ^{});
    usleep(200000);  // Metal lets go of the last ones after their handlers
    u->mb = footprint_mb() - u->mb;
    u->after[0] = live[0], u->after[1] = live[1];
    // Never committed until 1000 more were made: 4 the game retained, and one it only left to the pool.
    count_gone(SEND(void *)(u->queue, @selector(commandBuffer)), 2);
    // And one finished before them, that the game keeps.
    void *open[4], *old = upload_buffer(u->queue, 0);
    commit(old);
    SEND(void)(old, @selector(waitUntilCompleted));
    for (int i = 0; i < 4; i++) open[i] = upload_buffer(u->queue, 0);
    for (int i = 0; i < 1000; i++) {
        void *cb = upload_buffer(u->queue, 0);
        commit(cb);
        let_go(cb);
    }
    for (int i = 0; i < 4; i++) {
        commit(open[i]);
        dispatch_async_f(releaser, open[i], let_go);
    }
    dispatch_async_f(releaser, old, let_go);
    dispatch_sync(releaser, ^{});
    return NULL;
}
// Thread A makes a blit encoder and encodes with it while thread B, in a pool that drains, makes 40 more command buffers and
// blit encoders and ends none.
typedef struct { void *queue, *src, *dst, *e; } two_t;
static void *thread_b(void *arg) {
    two_t *w = arg;
    void *cbs[20], *es[20];
    @autoreleasepool {
        for (int i = 0; i < 20; i++) {
            cbs[i] = upload_buffer(w->queue, 0);
            es[i] = SEND(void *)(cbs[i], @selector(blitCommandEncoder));
            CFRetain(es[i]);
        }
    }
    for (int i = 0; i < 20; i++) {
        SEND(void)(es[i], @selector(endEncoding));
        CFRelease(es[i]);
        SEND(void)(cbs[i], @selector(commit));
        CFRelease(cbs[i]);
    }
    return NULL;
}
static void *thread_a(void *arg) {
    two_t *w = arg;
    @autoreleasepool {
        void *cb = upload_buffer(w->queue, 0), *e = SEND(void *)(cb, @selector(blitCommandEncoder));
        count_gone(e, 2);
        pthread_t b;
        pthread_create(&b, NULL, thread_b, w);
        pthread_join(b, NULL);
        if (live[2] == 2) {  // else e is gone, and using it would crash; one is upload_thread's
            SEND(void, void *, NSUInteger, void *, NSUInteger, NSUInteger)
                (e, @selector(copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:), w->src, 0, w->dst, 0, 4096);
            SEND(void)(e, @selector(endEncoding));
            w->e = e;
        }
        SEND(void)(cb, @selector(commit));
        SEND(void)(cb, @selector(waitUntilCompleted));
        if (SEND(NSUInteger)(cb, @selector(status)) != MTLCommandBufferStatusCompleted) w->e = NULL;
        CFRelease(cb);
    }
    return NULL;
}
// fixed: the library is loaded, and the counts stay flat; else this shows that they grow without it.
static int pool(id<MTLDevice> dev, bool fixed) {
    alarm(60);  // a queue that waits forever ends the test
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    q.label = @"Engine Command Queue";
    id<MTLBuffer> src = [dev newBufferWithLength:4096 options:0], dst = [dev newBufferWithLength:4096 options:0];
    upload_t u = {(__bridge void *)q, (__bridge void *)src, (__bridge void *)dst, {0}, 0};
    pthread_t t;
    pthread_create(&t, NULL, upload_thread, &u);
    pthread_join(t, NULL);
    printf("       after %d uploads: %ld command buffers and %ld blit encoders alive, %.1f MB more for the last %d\n", UPLOADS, u.after[0], u.after[1], u.mb, UPLOADS * 4 / 5);
    if (!fixed) {
        check(u.after[0] == UPLOADS && u.after[1] == UPLOADS, "without boost every one stays");
        return failures ? 1 : 0;
    }
    check(u.after[0] + u.after[1] <= 16, "with boost at most 16 are kept");
    printf("       %d let go of, %d handlers run, %d wrong\n", finished, handled, wrong);
    check(finished == UPLOADS + 1005 && handled == finished && !wrong,
          "each was the game's to use until another thread let go of it, also 4 committed 1000 others later and 1 finished before those");
    check(live[2] == 1, "one never committed and not retained is left to the pool");
    ((uint8_t *)src.contents)[4095] = 7;
    two_t two = {(__bridge void *)q, (__bridge void *)src, (__bridge void *)dst, NULL};
    pthread_create(&t, NULL, thread_a, &two);
    pthread_join(t, NULL);
    check(two.e && ((uint8_t *)dst.contents)[4095] == 7, "a thread's blit encoder outlives the pool of another that makes 40 more");
    // Another queue's are the pool's, as without boost.
    id<MTLCommandQueue> other = [dev newCommandQueue];
    const long before = live[0];
    @autoreleasepool {
        void *cb = upload_buffer((__bridge void *)other, 0);
        CFRelease(cb);
        check(live[0] == before + 1, "another queue's waits for the pool");
    }
    check(live[0] == before, "and goes with it");
    // On a thread with a pool, dropped without a commit: the pool of a later one takes them, none stays.
    for (int i = 0; i < DROPPED; i++) @autoreleasepool { CFRelease(upload_buffer((__bridge void *)q, 0)); }
    check(live[0] <= 16, "200 dropped without a commit don't fill the queue (64), and go with a pool");
    return failures ? 1 : 0;
}

static _Atomic int size_asked;  // how often a texture was asked its size in memory
static IMP o_size;
static NSUInteger w_size(id t, SEL s) { size_asked++; return ((NSUInteger (*)(id, SEL))o_size)(t, s); }
static int health(id<MTLDevice> dev) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(shader_src) options:nil error:nil];
    id<MTLRenderPipelineState> tap = tap_pipeline(dev, lib);
    pose_as(tap, p2c_kinds[TAP_KIND].fs);
    MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:128 height:64 mipmapped:YES];
    bd.usage = MTLTextureUsageRenderTarget;
    bd.storageMode = MTLStorageModePrivate;
    id<MTLTexture> a = [dev newTextureWithDescriptor:bd];
    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:512 height:512 mipmapped:YES];
    md.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 1 << 20;
    hd.storageMode = MTLStorageModePrivate;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.drawableSize = CGSizeMake(256, 128);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    q.label = @"Engine Command Queue";
    id set = nil;
    if (@available(macOS 15, *)) set = [dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];

    const NSUInteger one = [dev newTextureWithDescriptor:md].allocatedSize;
    o_size = method_setImplementation(class_getInstanceMethod([(id)a class], @selector(allocatedSize)), (IMP)w_size);

    // Kept: 3 command buffers never committed, each with a small pass run as compute that made a view of a mip level (the
    // arguments are no real ones), one of those passes' encoders, and 12 finished command buffers.
    // Passes that can't merge, in a command buffer of their own: 66 a frame, and once 4 parallel ones more.
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:8 height:8 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tiny[2] = {[dev newTextureWithDescriptor:td], [dev newTextureWithDescriptor:td]};
    NSMutableArray *kept = [NSMutableArray new];
    id<MTLBuffer> none = [dev newBufferWithLength:256 options:0];
    id (^never)(void) = ^{
        id<MTLCommandBuffer> cb = [q commandBuffer];
        [kept addObject:cb];
        return post(cb, [dev newTextureWithDescriptor:md], 1, tap, ^(id<MTLRenderCommandEncoder> x) { [x setFragmentBuffer:none offset:0 atIndex:2]; });
    };
    @autoreleasepool {
        for (int i = 0; i < 3; i++) {
            id e = never();
            if (!i) [kept addObject:e];
        }
        for (int i = 0; i < 12; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [cb commit];
            [kept addObject:cb];
        }
    }
    const CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 4;
    bool slow = false, fourth = false, sets = false;  // sets: residency sets exist, macOS 15 and later
    for (int i = 0; CFAbsoluteTimeGetCurrent() < end; i++) @autoreleasepool {
        id<CAMetalDrawable> d = [layer nextDrawable];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        for (int k = 0; k < 66; k++) load_pass(cb, tiny[k & 1], 0);
        for (int k = 0; !i && k < 4; k++) parallel_pass(cb, tiny[k & 1]);
        [cb commit];
        cb = [q commandBuffer];
        load_pass(cb, d.texture, 0);
        load_pass(cb, a, 0);
        [cb pushDebugGroup:@"x"];
        load_pass(cb, a, 0);  // prevented by the push
        load_pass(cb, a, 0);  // merged
        load_pass(cb, a, 0);  // and this one
        [cb popDebugGroup];
        load_pass(cb, a, 1);  // another size, so not by the pop
        load_pass(cb, a, 0);
        if (!fourth && CFAbsoluteTimeGetCurrent() > end - 1.9) {  // a fourth, 2.1 s later: the views of the first two go
            fourth = true;
            (void)never();
        }
        if (@available(macOS 15, *)) {
            sets = true;
            [cb useResidencySet:set];
            [cb pushDebugGroup:@"y"];
            load_pass(cb, a, 0);  // prevented by the set, which came first
            [cb useResidencySet:set];
            [cb popDebugGroup];
            [[cb blitCommandEncoder] endEncoding];
            load_pass(cb, a, 0);  // by the blit
        }
        [cb presentDrawable:d];
        [cb commit];
        if (!slow && i > 60) {  // one slow frame: 3 pipelines and 2 textures
            slow = true;
            [cb waitUntilScheduled];  // presents then, not at the commit
            usleep(5000);
            tap_pipeline(dev, lib);
            tap_pipeline(dev, lib);
            id<MTLLibrary> kl = [dev newLibraryWithSource:@"kernel void k() {}" options:nil error:nil];
            [dev newComputePipelineStateWithFunction:[kl newFunctionWithName:@"k"] error:nil];
            bd.width = bd.height = 16, bd.mipmapLevelCount = 1;
            [dev newTextureWithDescriptor:bd];
            [heap newTextureWithDescriptor:bd];
            usleep(80000);
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.012, false);
    }
    NSString *log = [NSString stringWithContentsOfFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/poe2-mac-boost.log"] encoding:NSUTF8StringEncoding error:nil];
    const NSRange from = [log rangeOfString:@"boost: health"];
    const char *l = from.length ? [log substringFromIndex:from.location].UTF8String : "";
    printf("%s", l);
    float splits_seen = 0;
    int most = 0, n_splits = 0;
    const char *s = strstr(l, "splits ");
    check(s && sscanf(s, "splits %d (%f per frame), at most %d render passes in a command buffer", &n_splits, &splits_seen, &most) == 3 && fabsf(splits_seen - 1) < 0.11 && n_splits > 60 && most == 70,
          "one split a frame, and the most passes in a command buffer over all its parts: 70");
    s = strstr(l, "made pipelines");
    check(s && strstr(l, ": 1 made pipelines (3), 1 made textures (2),"), "the slow frame: 3 pipelines and 2 textures");
    float x[4] = {0}, cut[2] = {0};
    s = strstr(l, "render passes per frame: ");
    check(s && sscanf(s, "render passes per frame: 256x128 x%f, 128x64 x%f, 64x32 x%f, 8x8 x%*f; drawable 256x128; merges prevented by a debug group %f, by a residency set %f",
                      &x[0], &x[1], &x[2], &cut[0], &cut[1]) == 5, "the sizes, largest first, and the drawable's");
    check(fabsf(x[0] - 1) < 0.11 && fabsf(x[1] - (sets ? 5 : 3)) < 0.11 && fabsf(x[2] - 1) < 0.11, "passes per frame: 1, 5 (two of 7 merged; 3 without residency sets) and 1");
    check(fabsf(cut[0] - 1) < 0.11 && fabsf(cut[1] - sets) < 0.11, "one merge a frame prevented by a debug group and one by a residency set");
    float foot = 0, comp = -1, metal = 0, mb = 0;
    long tex = 0, views = 0, alive = 0, states = 0, open = 0, gpu = -1, small = 0;
    s = strstr(l, "memory: footprint");
    check(s && sscanf(s, "memory: footprint %f GB, compressed %f GB, Metal %f GB; boost keeps %ld textures (%f MB) for %ld views, command buffers: %ld alive, %ld with boost's state, %ld not committed, %ld on the GPU, small passes: %ld alive",
                      &foot, &comp, &metal, &tex, &mb, &views, &alive, &states, &open, &gpu, &small) == 11, "the memory line");
    check(foot > 0 && comp >= 0 && gpu >= 0 && gpu <= 9, "its sizes, and at most 9 command buffers on the GPU");
    check(tex == 2 && views == 2 && fabs(mb - 2 * one / 1048576.0) < 0.051, "2 textures kept for 2 views, after a fourth pushed out the first two");
    check(size_asked == 4, "each was asked its size once, not for the log");
    check(open == 4 && alive >= 16 + 4 && alive <= 16 + 16 && states == alive && small == 1, "4 command buffers never committed, 12 finished ones kept, at most 16 held, 1 small pass");
    s = strstr(l, "still there");
    check(s && strstr(l, "boost: 12 command buffers still there 2 s or more after use, made on thread main (") && strstr(s, ") at host_kernels+0x") && !strstr(s + 1, "still there"),
          "the 12 kept ones, by where they were made, and nothing else");
    s = strstr(l, "footprint by use: graphics ");
    check(s && strstr(s, "by tag: "), "the footprint by use");
    (void)kept;
    return failures ? 1 : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("host_kernels: no Metal device\n"); return 3; }
        if (!strcmp(argv[1], "kernels")) return kernels(dev);
        splits = argc > 3 && !strcmp(argv[3], "split");
        if (!strcmp(argv[1], "health")) return health(dev);
        if (!strcmp(argv[1], "pool")) return pool(dev, argc > 2);
        if (!strcmp(argv[1], "passes")) return passes(dev, argc > 2 ? argv[2] : NULL);
        return 2;
    }
}
