// The game's compute encoders are serial (each dispatch waits for the previous one), although its renderer already
// emits a memory barrier wherever a dispatch depends on an earlier one (D3D12 UAV barrier semantics). Opening them as
// concurrent lets independent dispatches overlap (measured +47% fps). Only encoders requested from the main
// executable's code: MetalFX and other frameworks rely on serial order inside their encoders.
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include "compute.h"
#include "diag.h"
#include "hooks.h"
#include "log.h"

__thread const void *compute_caller;
static IMP o_compute, o_compute_type;  // autoreleased returns (not new…): no BOOST_RETAINED
static const void *game_header;
static uintptr_t game_text;  // its __TEXT, where the calls come from
static unsigned long game_text_size;

bool compute_from_game(const void *ret) {
    if (compute_caller) ret = compute_caller;
    if ((uintptr_t)ret - game_text < game_text_size) return true;
    Dl_info di;  // slow (0.4 us): only for other callers
    return game_header && dladdr(ret, &di) && di.dli_fbase == game_header;
}
// Both originals are stored by boost_swap before their hook is published; h_compute is installed after
// o_compute_type is stored, and still falls back to o_compute if that swap found no method.
static id h_compute(id cb, SEL cmd) {
    IMP plain = __atomic_load_n(&o_compute, __ATOMIC_ACQUIRE);
    IMP typed = __atomic_load_n(&o_compute_type, __ATOMIC_ACQUIRE);
    if (typed && compute_from_game(__builtin_return_address(0))) {
        diag_count(&diag_concurrent_encoders);
        return ((id (*)(id, SEL, MTLDispatchType))typed)(cb, @selector(computeCommandEncoderWithDispatchType:), MTLDispatchTypeConcurrent);
    }
    return ((id (*)(id, SEL))plain)(cb, cmd);
}
static id h_compute_type(id cb, SEL cmd, MTLDispatchType t) {
    if (compute_from_game(__builtin_return_address(0))) {
        t = MTLDispatchTypeConcurrent;
        diag_count(&diag_concurrent_encoders);
    }
    return ((id (*)(id, SEL, MTLDispatchType))__atomic_load_n(&o_compute_type, __ATOMIC_ACQUIRE))(cb, cmd, t);
}

void compute_find_game(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (_dyld_get_image_header(i)->filetype == MH_EXECUTE) { game_header = _dyld_get_image_header(i); break; }
    if (game_header) game_text = (uintptr_t)getsegmentdata(game_header, "__TEXT", &game_text_size);
}
void compute_install(Class cb_class) {
    // Order matters: the type hook first, so h_compute never finds o_compute_type unset while its swap is still to come.
    IMP typed = boost_swap(cb_class, @selector(computeCommandEncoderWithDispatchType:), (IMP)h_compute_type, &o_compute_type);
    IMP plain = boost_swap(cb_class, @selector(computeCommandEncoder), (IMP)h_compute, &o_compute);
    if (typed && plain) boost_log("boost: concurrent compute on (command buffer %s)", class_getName(cb_class));
}
