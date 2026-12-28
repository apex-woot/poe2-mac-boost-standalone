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
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <unistd.h>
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
}

// --- the small passes' bookkeeping ------------------------------------------------------------------------------------
// What reaches Metal: the useResource calls, in order, and the last texture view made.
static struct { void *r; MTLResourceUsage u; MTLRenderStages g; } seen[64];
static int n_seen, seen_compute;
static __weak id last_view;
static IMP o_use_r, o_use_c, o_view;
static void see(id r, MTLResourceUsage u, MTLRenderStages g) { if (n_seen < 64) { seen[n_seen].r = (__bridge void *)r; seen[n_seen].u = u; seen[n_seen].g = g; } n_seen++; }
static void w_use_r(id e, SEL s, id r, MTLResourceUsage u, MTLRenderStages g) { see(r, u, g); ((void (*)(id, SEL, id, MTLResourceUsage, MTLRenderStages))o_use_r)(e, s, r, u, g); }
static void w_use_c(id e, SEL s, id r, MTLResourceUsage u) { see(r, u, 0); seen_compute++; ((void (*)(id, SEL, id, MTLResourceUsage))o_use_c)(e, s, r, u); }
typedef id (*view_fn)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) __attribute__((ns_returns_retained));
__attribute__((ns_returns_retained)) static id w_view(id t, SEL s, MTLPixelFormat f, MTLTextureType y, NSRange l, NSRange c) {
    id v = ((view_fn)o_view)(t, s, f, y, l, c);
    last_view = v;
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

    // A mip level is written through a view the library makes and forgets after 2 s. A command buffer without retained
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
        post(next, mip[1], 1, tap, first);  // the library empties its view cache here
        if (small) check(view != nil, "unretained references: the view outlives the cache while the GPU needs it");
        [next commit];
    }
    go.signaledValue = 1;
    check(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) && !failed, "unretained references: completed without error");
    check(region_is(mip[0], 1, MTLRegionMake2D(0, 0, 32, 32), 10), "unretained references: the mip level is right");
    for (int i = 0; small && view && i < 100; i++) usleep(10000);
    if (small) check(!view, "and the view is gone once the GPU is done, the command buffer still held");
}

static int passes(id<MTLDevice> dev, const char *expect) {
    if (expect) early(dev, !strcmp(expect, "early"));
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
    return failures ? 1 : 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("host_kernels: no Metal device\n"); return 3; }
        if (!strcmp(argv[1], "kernels")) return kernels(dev);
        if (!strcmp(argv[1], "passes")) return passes(dev, argc > 2 ? argv[2] : NULL);
        return 2;
    }
}
