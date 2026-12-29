#import <Metal/Metal.h>
#include "compute.h"
#include "diag.h"
#include "log.h"
#include "metal.h"
#include "passes.h"

void boost_metal_early(boost_settings_t s) {
    if (!s.small_passes) return;  // the only part with device-level hooks
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return;  // boost_metal_start logs it
    if (passes_install_early(dev, s.small_passes, s.merge_passes)) boost_log("boost: pipeline hooks on");
}

void boost_metal_start(boost_settings_t s) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { boost_log("boost: no Metal device"); return; }
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];  // throwaway: only its class is wanted
    if (!cb) { boost_log("boost: no command buffer"); return; }
    Class cls = [(id)cb class];
    compute_find_game();
    diag_install(cls, dev);  // first: every other command-buffer hook wraps its counting
    if (s.concurrent_compute) compute_install(cls);
    passes_install(dev, cls, s.small_passes, s.merge_passes);  // last: its command-buffer hooks wrap compute's
}
