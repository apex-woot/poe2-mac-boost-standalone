// Diagnostics for bug reports: see diag.h. Everything here is logged by boost_log; the hooks only count.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <math.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <pthread.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#import "diag.h"
#import "hooks.h"
#import "log.h"
#import "passes.h"

_Atomic unsigned long diag_small_passes, diag_merged_passes, diag_concurrent_encoders, diag_cut_debug, diag_cut_residency,
    diag_splits, diag_most_passes;
_Atomic long diag_states, diag_cbs_open, diag_proxies;
_Atomic bool diag_sampling;

#ifdef BOOST_DEV
#define HEALTH_EVERY 30.0  // dev build: often, to see it work
#define SAMPLE_SECS 5.0
#else
#define HEALTH_EVERY 300.0  // a health line every 5 minutes
#ifndef SAMPLE_SECS         // the tests set these two
#define SAMPLE_SECS 10.0    // GPU time and errors measured for the 10 seconds before it
#endif
#endif
#ifndef FIRST_SAMPLE
#define FIRST_SAMPLE 20.0  // seconds after launch
#endif

// ---- The Mac, the GPU, the displays ------------------------------------------------------------------------------

static NSString *sysctl_string(const char *name) {
    char buf[256];
    size_t n = sizeof buf;
    return sysctlbyname(name, buf, &n, NULL, 0) ? @"?" : [NSString stringWithUTF8String:buf];
}
static long long sysctl_number(const char *name) {
    long long v = 0;
    size_t n = sizeof v;
    if (sysctlbyname(name, &v, &n, NULL, 0)) return -1;
    return n == sizeof(int) ? *(int *)&v : v;
}

// The GPU's core count, from the accelerator's registry entry (-1 if not found).
static long gpu_cores(void) {
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &it) != KERN_SUCCESS) return -1;
    long cores = -1;
    for (io_object_t e; (e = IOIteratorNext(it)); IOObjectRelease(e)) {
        CFTypeRef v = IORegistryEntryCreateCFProperty(e, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0);
        if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberLongType, &cores);
        if (v) CFRelease(v);
    }
    IOObjectRelease(it);
    return cores;
}

static const char *thermal_name(NSProcessInfoThermalState t) {
    switch (t) {
        case NSProcessInfoThermalStateNominal: return "nominal";
        case NSProcessInfoThermalStateFair: return "fair";
        case NSProcessInfoThermalStateSerious: return "serious";
        case NSProcessInfoThermalStateCritical: return "critical";
    }
    return "?";
}

static void log_mac(void) {
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    boost_log("boost: mac %s, %s (%lld performance + %lld efficiency cores), %.0f GB memory, macOS %s",
              sysctl_string("hw.model").UTF8String, sysctl_string("machdep.cpu.brand_string").UTF8String,
              sysctl_number("hw.perflevel0.physicalcpu"), sysctl_number("hw.perflevel1.physicalcpu"),
              sysctl_number("hw.memsize") / 1073741824.0, pi.operatingSystemVersionString.UTF8String);
    boost_log("boost: power: Low Power Mode %s, thermal state %s", pi.lowPowerModeEnabled ? "on" : "off",
              thermal_name(pi.thermalState));
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { boost_log("boost: gpu: no Metal device"); return; }
    int family = 0;
    for (int f = 1012; f >= 1001 && !family; f--)
        if ([dev supportsFamily:(MTLGPUFamily)f]) family = f - 1000;
    boost_log("boost: gpu %s, %ld cores, Apple GPU family %d%s, working set %.0f GB", dev.name.UTF8String, gpu_cores(), family,
              [dev supportsFamily:MTLGPUFamilyMetal3] ? ", Metal 3" : "", dev.recommendedMaxWorkingSetSize / 1073741824.0);
}

static NSString *last_displays;
static void log_displays(const char *why) {  // main thread; only when something changed (the game posts the change often)
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    int i = 0;
    for (NSScreen *s in screens) {
        const CGDirectDisplayID did = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
        const size_t pw = m ? CGDisplayModeGetPixelWidth(m) : 0, ph = m ? CGDisplayModeGetPixelHeight(m) : 0;
        if (m) CGDisplayModeRelease(m);
        [lines addObject:[NSString stringWithFormat:@"display %d%s%s \"%@\": %.0fx%.0f points, scale %.0f, %zux%zu pixels, notch %.1f points, up to %ld Hz", ++i,
                  CGDisplayIsBuiltin(did) ? " built-in" : "", s == NSScreen.mainScreen ? " main" : "", s.localizedName,
                  s.frame.size.width, s.frame.size.height, s.backingScaleFactor, pw, ph, s.safeAreaInsets.top,
                  (long)s.maximumFramesPerSecond]];
    }
    NSString *all = [lines componentsJoinedByString:@"\n"];
    if ([all isEqualToString:last_displays]) return;
    last_displays = all;
    boost_log("boost: displays (%s): %lu", why, (unsigned long)screens.count);
    for (NSString *l in lines) boost_log("boost: %s", l.UTF8String);
}

// The other libraries from these projects loaded into the game (by file name only).
static void log_libraries(void) {
    NSMutableArray *names = [NSMutableArray array];
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *p = _dyld_get_image_name(i), *b = p ? strrchr(p, '/') : NULL;
        b = b ? b + 1 : p;
        if (b && !strncmp(b, "libpoe2", 7)) [names addObject:@(b)];
    }
    boost_log("boost: loaded: %s", [names componentsJoinedByString:@", "].UTF8String);
}

static void log_game(boost_settings_t s) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    boost_log("boost: game version %s (%s)", [info[@"CFBundleShortVersionString"] description].UTF8String,
              [info[@"CFBundleVersion"] description].UTF8String);
    boost_log("boost: settings: boost %s, concurrent compute %s, notch fullscreen size %s, small passes as compute %s, pass merging %s",
              s.enabled ? "on" : "off", s.concurrent_compute ? "on" : "off", s.notch ? "on" : "off",
              s.small_passes ? "on" : "off", s.merge_passes ? "on" : "off");
}

// ---- The game's graphics settings: the [DISPLAY] section of its config -------------------------------------------

static NSString *config_path(void) {  // as notch.m finds it
    NSString *p = [[NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Preferences"]
                   stringByAppendingPathComponent:@"poe2_production_Config.ini"];
    if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    p = [NSHomeDirectory() stringByAppendingPathComponent:
         @"Library/Application Support/Steam/steamapps/common/Path of Exile 2/Preferences/poe2_production_Config.ini"];
    return [NSFileManager.defaultManager fileExistsAtPath:p] ? p : nil;
}
// key=value pairs of [DISPLAY], in file order. No other section: [LOGIN] holds account details.
static NSArray<NSArray<NSString *> *> *display_settings(void) {
    NSString *path = config_path();
    NSString *text = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] : nil;
    if (!text) return nil;
    NSMutableArray *out = [NSMutableArray array];
    bool in_display = false;
    for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *l = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" \t\r\uFEFF"]];
        if ([l hasPrefix:@"["]) { in_display = [l isEqualToString:@"[DISPLAY]"]; continue; }
        const NSRange eq = [l rangeOfString:@"="];
        if (in_display && eq.location != NSNotFound && eq.location > 0)
            [out addObject:@[[l substringToIndex:eq.location], [l substringFromIndex:eq.location + 1]]];
    }
    return out;
}
static NSArray<NSArray<NSString *> *> *last_settings;
static void log_settings_changes(void) {
    NSArray *now = display_settings();
    if (!now) return;
    if (!last_settings) {
        NSMutableArray *kv = [NSMutableArray array];
        for (NSArray *p in now) [kv addObject:[NSString stringWithFormat:@"%@=%@", p[0], p[1]]];
        boost_log("boost: game graphics settings: %s", [kv componentsJoinedByString:@" "].UTF8String);
    } else if (![now isEqualToArray:last_settings]) {
        NSMutableDictionary *before = [NSMutableDictionary dictionary];
        for (NSArray *p in last_settings) before[p[0]] = p[1];
        NSMutableArray *ch = [NSMutableArray array];
        for (NSArray *p in now)
            if (![before[p[0]] isEqualToString:p[1]]) [ch addObject:[NSString stringWithFormat:@"%@ %@ -> %@", p[0], before[p[0]] ?: @"(none)", p[1]]];
        if (ch.count) boost_log("boost: game graphics settings changed: %s", [ch componentsJoinedByString:@", "].UTF8String);
    }
    last_settings = now;
}

// ---- How the game runs: frames, GPU time, GPU errors --------------------------------------------------------------
// Frames are counted and timed all the time (one lock and two kernel calls per frame, about 1 us). GPU time and GPU
// errors need a completion handler on each command buffer, which costs the game's thread about 3 µs a command buffer (Metal allocates for it), so they are sampled: for
// SAMPLE_SECS every HEALTH_EVERY seconds, and once soon after launch. Averaged, about 0.01% of a frame.

static os_unfair_lock lk = OS_UNFAIR_LOCK_INIT;
static unsigned long n_frames, n_cbs, n_errors;  // n_cbs, n_errors: in samples only
static _Atomic unsigned long n_sent;             // command buffers committed in samples: over n_cbs, those not completed
static _Atomic bool active = true;               // the game is the app in front; behind another it limits itself to 30 fps
static unsigned long n_background;               // frames presented while it wasn't
static _Atomic unsigned long made_pipelines, made_textures;  // the game's calls that make one, on any thread
enum { FT_BINS = 346 };  // frame times from 1 ms to 1 s in steps of 2%: bin = 50 ln(ms)
static uint32_t ft_hist[FT_BINS];
static uint64_t last_present;
static double gpu_busy, gpu_last_end;  // seconds of GPU time in samples (overlaps counted once), end of the latest command buffer
static _Atomic unsigned long last_w, last_h;  // a recent presented drawable's size
static __weak CAMetalLayer *game_layer;       // and its layer
// Frames over SLOW_MS, by what happened in them, so that a stall can be told apart. PAGES (1 MB) or more read from disk or
// decompressed count: a few are normal.
#define SLOW_MS 50
enum { PAGES = 64, MADE_PIPELINES = 0, MADE_TEXTURES, READ_PAGES, DECOMPRESSED, CAUSES };
typedef struct { unsigned long frames, none, with[CAUSES], n[CAUSES]; } slow_t;
static slow_t slow;
static IMP o_commit, o_add_done, o_present, o_present_t, o_present_d;
static _Thread_local bool in_present;  // -present may call -presentAfterMinimumDuration: count the frame once

static void note_error(id<MTLCommandBuffer> cb, unsigned long n) {
    if (n > 10 && n % 100) return;  // the first 10, then every 100th
    NSError *e = cb.error;
    boost_log("boost: GPU error %lu: %s (%s %ld)%s%s", n, e.localizedDescription.UTF8String ?: "?", e.domain.UTF8String ?: "?",
              (long)e.code, cb.label.length ? ", command buffer " : "", cb.label.UTF8String ?: "");
}
// Global block (captures nothing).
static void (^done)(id<MTLCommandBuffer>) = ^(id<MTLCommandBuffer> cb) {
    const CFTimeInterval a = cb.GPUStartTime, b = cb.GPUEndTime;
    const bool err = cb.status == MTLCommandBufferStatusError;
    unsigned long ne = 0;
    os_unfair_lock_lock(&lk);
    n_cbs++;
    if (err) ne = ++n_errors;
    if (a > 0 && b > a) {
        const double s = a > gpu_last_end ? a : gpu_last_end;
        if (b > s) gpu_busy += b - s;
        if (b > gpu_last_end) gpu_last_end = b;
    }
    os_unfair_lock_unlock(&lk);
    if (err) note_error(cb, ne);
};
static void h_commit(id cb, SEL s) {
    if (atomic_load_explicit(&diag_sampling, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&n_sent, 1, memory_order_relaxed);
        ((void (*)(id, SEL, id))o_add_done)(cb, @selector(addCompletedHandler:), done);  // the real one, never another hook
    }
    ((void (*)(id, SEL))o_commit)(cb, s);
}
static bool task_figures(task_vm_info_data_t *vi, task_events_info_data_t *ev) {  // about 0.4 us each; ev NULL: not wanted
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT, k = TASK_EVENTS_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)vi, &n) == KERN_SUCCESS &&
           (!ev || task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)ev, &k) == KERN_SUCCESS);
}
// What this process has done so far, by cause.
static void causes(unsigned long c[CAUSES]) {
    task_vm_info_data_t vi = {0};
    task_events_info_data_t ev = {0};
    task_figures(&vi, &ev);
    c[MADE_PIPELINES] = atomic_load(&made_pipelines), c[MADE_TEXTURES] = atomic_load(&made_textures);
    c[READ_PAGES] = (unsigned)ev.pageins, c[DECOMPRESSED] = (unsigned)vi.decompressions;
}
static void count_frame(id drawable) {
    unsigned long c[CAUSES];
    static unsigned long last_c[CAUSES];
    os_unfair_lock_lock(&lk);
    causes(c);  // under the lock: read before it, two threads presenting could store theirs in the wrong order
    static bool was_active;
    const unsigned long n = n_frames++;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const double ms = (now - last_present) / 1e6;
    const bool front = atomic_load_explicit(&active, memory_order_relaxed);
    if (!front) n_background++;
    else if (last_present && was_active && ms <= 1000) {  // longer: the game wasn't presenting
        ft_hist[ms > 1 ? (int)(50 * log(ms)) : 0]++;
        if (ms > SLOW_MS) {
            bool any = false;
            for (int i = 0; i < CAUSES; i++) {
                const unsigned long k = c[i] - last_c[i];
                if (k < (i < READ_PAGES ? 1 : PAGES)) continue;
                any = true, slow.with[i]++, slow.n[i] += k;
            }
            slow.frames++, slow.none += !any;
        }
    }
    was_active = front, last_present = now;
    memcpy(last_c, c, sizeof c);
    os_unfair_lock_unlock(&lk);
    if (n % 64 == 0 && [drawable respondsToSelector:@selector(texture)]) {  // the size, now and then
        id<MTLTexture> t = [(id<CAMetalDrawable>)drawable texture];
        game_layer = [(id<CAMetalDrawable>)drawable layer];
        atomic_store_explicit(&last_w, t.width, memory_order_relaxed);
        atomic_store_explicit(&last_h, t.height, memory_order_relaxed);
    }
    if (!n) boost_log("boost: first frame presented, %lux%lu", atomic_load(&last_w), atomic_load(&last_h));
}
// A frame is a drawable presented: -[CAMetalDrawable present...], which is also what -[MTLCommandBuffer presentDrawable:] does.
static void h_present(id d, SEL s) {
    count_frame(d);
    in_present = true;
    ((void (*)(id, SEL))o_present)(d, s);
    in_present = false;
}
static void h_present_t(id d, SEL s, CFTimeInterval t) {
    if (!in_present) count_frame(d);
    ((void (*)(id, SEL, CFTimeInterval))o_present_t)(d, s, t);
}
static void h_present_d(id d, SEL s, CFTimeInterval t) {
    if (!in_present) count_frame(d);
    ((void (*)(id, SEL, CFTimeInterval))o_present_d)(d, s, t);
}

// The calls that make a pipeline or a texture, counted. Of the many Metal has, these are the ones the game's code makes.
typedef id (*pipeline_fn)(id, SEL, id, NSError **) BOOST_RETAINED;
typedef id (*texture_fn)(id, SEL, MTLTextureDescriptor *) BOOST_RETAINED;
static IMP o_render_pipeline, o_compute_pipeline, o_texture, o_heap_texture;
#define ORIG(o) __atomic_load_n(&(o), __ATOMIC_ACQUIRE)
BOOST_RETAINED static id h_render_pipeline(id d, SEL s, MTLRenderPipelineDescriptor *p, NSError **e) {
    diag_count(&made_pipelines);
    return ((pipeline_fn)ORIG(o_render_pipeline))(d, s, p, e);
}
BOOST_RETAINED static id h_compute_pipeline(id d, SEL s, id<MTLFunction> f, NSError **e) {
    diag_count(&made_pipelines);
    return ((pipeline_fn)ORIG(o_compute_pipeline))(d, s, f, e);
}
BOOST_RETAINED static id h_texture(id d, SEL s, MTLTextureDescriptor *t) {
    diag_count(&made_textures);
    return ((texture_fn)ORIG(o_texture))(d, s, t);
}
BOOST_RETAINED static id h_heap_texture(id h, SEL s, MTLTextureDescriptor *t) {
    diag_count(&made_textures);
    return ((texture_fn)ORIG(o_heap_texture))(h, s, t);
}
static void count_making(id<MTLDevice> dev) {
    Class c = [(id)dev class];
    boost_swap(c, @selector(newRenderPipelineStateWithDescriptor:error:), (IMP)h_render_pipeline, &o_render_pipeline);
    boost_swap(c, @selector(newComputePipelineStateWithFunction:error:), (IMP)h_compute_pipeline, &o_compute_pipeline);
    boost_swap(c, @selector(newTextureWithDescriptor:), (IMP)h_texture, &o_texture);
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];  // a throwaway heap, for its class
    hd.size = 16384;
    hd.storageMode = MTLStorageModePrivate;
    boost_swap([(id)[dev newHeapWithDescriptor:hd] class], @selector(newTextureWithDescriptor:), (IMP)h_heap_texture, &o_heap_texture);
}

// ---- The game's Metal objects that stay -----------------------------------------------------------------------------

// Counted by kind, thread and the calls that made them. Those used before a sample began and still there at its end stay.
enum { PLACES = 64, CALLS = 4, PLACES_SHOWN = 8, STAY_LOGGED = 10 };  // the layer keeps up to 3 drawables: under 10 isn't logged
typedef struct {
    void *calls[CALLS];
    uint64_t tid;
    char thread[32];
    diag_kind_t kind;
    long alive, used, recent;  // recent: of used, those since the last sample began
    void *one, *object;        // a used one's BoostMade, and the object
    unsigned sample;           // when it was used
    long refs;                 // to that object (log_stay)
} place_t;
static os_unfair_lock made_lk = OS_UNFAIR_LOCK_INIT;
static place_t places[PLACES];  // the first MADE_KINDS: all that don't fit in the others
static int n_places = MADE_KINDS;
static unsigned samples;

@interface BoostMade : NSObject {  // on the object, so it goes when the object does
@public
    place_t *place;
    void *object;  // still in memory while this is
    bool used;
    unsigned sample;  // when it was used
}
@end
@implementation BoostMade
- (void)dealloc {
    os_unfair_lock_lock(&made_lk);
    place->alive--;
    if (used) {
        place->used--;
        if (sample == samples) place->recent--;
    }
    if (place->one == (__bridge void *)self) place->one = NULL;
    os_unfair_lock_unlock(&made_lk);
}
@end
static const void *K_MADE = &K_MADE;

static place_t *place_for(diag_kind_t kind, void *const calls[CALLS], uint64_t tid) {  // with made_lk
    for (int i = MADE_KINDS; i < n_places; i++)
        if (places[i].kind == kind && places[i].tid == tid && !memcmp(places[i].calls, calls, sizeof places[i].calls)) return &places[i];
    if (n_places == PLACES) {
        places[kind].kind = kind;
        return &places[kind];
    }
    place_t *p = &places[n_places++];
    p->kind = kind, p->tid = tid;
    memcpy(p->calls, calls, sizeof p->calls);
    if (pthread_main_np()) strlcpy(p->thread, "main", sizeof p->thread);
    else pthread_getname_np(pthread_self(), p->thread, sizeof p->thread);
    return p;
}
void diag_made(id made, diag_kind_t kind, void *caller) {
    if (!made) return;
    void *stack[CALLS + 4], *calls[CALLS] = {caller};  // boost's own calls come first
    const int n = backtrace(stack, CALLS + 4);
    for (int i = 0; i < n; i++)
        if (stack[i] == caller) {
            for (int k = 0; k < CALLS && i + k < n; k++) calls[k] = stack[i + k];
            break;
        }
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    BoostMade *m = [BoostMade new];
    m->object = (__bridge void *)made;
    os_unfair_lock_lock(&made_lk);
    m->place = place_for(kind, calls, tid);
    m->place->alive++;
    os_unfair_lock_unlock(&made_lk);
    objc_setAssociatedObject(made, K_MADE, m, OBJC_ASSOCIATION_RETAIN);
}
void diag_used(id made) {
    __attribute__((objc_precise_lifetime)) BoostMade *m = objc_getAssociatedObject(made, K_MADE);  // let go of after the lock
    if (!m) return;
    os_unfair_lock_lock(&made_lk);
    if (!m->used) {
        m->used = true, m->sample = samples;
        m->place->used++, m->place->recent++;
        if (!m->place->one) m->place->one = (__bridge void *)m, m->place->object = m->object, m->place->sample = samples;
    }
    os_unfair_lock_unlock(&made_lk);
}
static long alive(diag_kind_t kind) {
    long n = 0;
    os_unfair_lock_lock(&made_lk);
    for (int i = 0; i < n_places; i++)
        if (places[i].kind == kind) n += places[i].alive;
    os_unfair_lock_unlock(&made_lk);
    return n;
}
static void stay_begin(void) {  // a sample begins
    os_unfair_lock_lock(&made_lk);
    samples++;
    for (int i = 0; i < n_places; i++) places[i].recent = 0;
    os_unfair_lock_unlock(&made_lk);
}
static int most_first(const void *a, const void *b) {
    const place_t *x = a, *y = b;
    const long n = x->used - x->recent, k = y->used - y->recent;
    return n < k ? 1 : n > k ? -1 : 0;
}
static void log_stay(void) {
    static const char *const names[MADE_KINDS] = {"command buffers", "blit encoders", "drawables"};
    place_t now[PLACES];
    os_unfair_lock_lock(&made_lk);
    const int n = n_places;
    memcpy(now, places, sizeof now);
    for (int i = 0; i < n; i++)  // under the lock: the object can't go away before its BoostMade has
        now[i].refs = now[i].one && now[i].sample != samples ? CFGetRetainCount(now[i].object) : 0;
    os_unfair_lock_unlock(&made_lk);
    qsort(now, n, sizeof *now, most_first);
    for (int i = 0; i < n && i < PLACES_SHOWN; i++) {
        const place_t *p = &now[i];
        if (p->used - p->recent < STAY_LOGGED) return;
        char from[400] = "";
        for (int k = 0; k < CALLS && p->calls[k]; k++) {
            Dl_info di;
            const size_t at = strlen(from);
            if (dladdr(p->calls[k], &di) && di.dli_fname) {
                const char *s = strrchr(di.dli_fname, '/');
                snprintf(from + at, sizeof from - at, "%s%s+0x%lx", k ? " < " : "", s ? s + 1 : di.dli_fname, (char *)p->calls[k] - (char *)di.dli_fbase);
            } else snprintf(from + at, sizeof from - at, "%s%p", k ? " < " : "", p->calls[k]);
        }
        boost_log("boost: %ld %s still there %.0f s or more after use, made on thread %s (%llu) at %s; references to one: %ld", p->used - p->recent,
                  names[p->kind], SAMPLE_SECS, p->thread[0] ? p->thread : "without a name", p->tid, from[0] ? from : "other places", p->refs);
    }
}
static IMP o_next_drawable;
static id h_next_drawable(id l, SEL s) {
    id d = ((id (*)(id, SEL))ORIG(o_next_drawable))(l, s);
    diag_made(d, MADE_DRAWABLE, __builtin_return_address(0));
    if (d) diag_used(d);
    return d;
}

static id<MTLDevice> gpu;
void diag_install(Class c, id<MTLDevice> dev) {
    gpu = dev;
    count_making(dev);
    Method m = class_getInstanceMethod(c, @selector(addCompletedHandler:));
    o_add_done = m ? method_getImplementation(m) : NULL;
    if (!o_add_done || !boost_swap(c, @selector(commit), (IMP)h_commit, &o_commit))
        boost_log("boost: diagnostics: GPU time and errors not measured (Metal methods missing)");
    // A throwaway drawable, only for its class. Released at once: kept alive, it slows every later command buffer by ~1.4 µs.
    Class dc = Nil;
    @autoreleasepool {
        CAMetalLayer *l = [CAMetalLayer layer];
        l.device = dev;
        l.drawableSize = CGSizeMake(16, 16);
        dc = [(id)[l nextDrawable] class];
    }
    [CATransaction flush];
    boost_swap([CAMetalLayer class], @selector(nextDrawable), (IMP)h_next_drawable, &o_next_drawable);
    const bool p = dc && boost_swap(dc, @selector(present), (IMP)h_present, &o_present) != NULL;
    if (p) {
        boost_swap(dc, @selector(presentAtTime:), (IMP)h_present_t, &o_present_t);
        boost_swap(dc, @selector(presentAfterMinimumDuration:), (IMP)h_present_d, &o_present_d);
    } else boost_log("boost: diagnostics: frames not counted (no drawable class)");
}

static double footprint_gb(void) {
    task_vm_info_data_t vi;
    return task_figures(&vi, NULL) ? vi.phys_footprint / 1073741824.0 : -1;
}

// ---- The sizes the game renders at -------------------------------------------------------------------------------

enum { SIZES = 64, SIZES_SHOWN = 8 };
typedef struct { unsigned long w, h, n; } size_count_t;
static size_count_t sizes[SIZES];  // in this sample; n 0: free
static unsigned long sizes_rest;   // passes of sizes past those
void diag_pass_size(MTLRenderPassDescriptor *d) {
    for (int i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[i];
        id<MTLTexture> t = a.texture;
        if (!t) continue;
        const unsigned long w = MAX(t.width >> a.level, 1u), h = MAX(t.height >> a.level, 1u);
        os_unfair_lock_lock(&lk);
        int k = 0;
        while (k < SIZES && sizes[k].n && (sizes[k].w != w || sizes[k].h != h)) k++;
        if (k < SIZES) sizes[k] = (size_count_t){w, h, sizes[k].n + 1};
        else sizes_rest++;
        os_unfair_lock_unlock(&lk);
        return;  // all attachments of a pass have one size, or it renders at the smallest
    }
}
static int by_area(const void *a, const void *b) {
    const size_count_t *x = a, *y = b;
    const unsigned long p = x->w * x->h, q = y->w * y->h;
    return (p < q) - (p > q);
}
// The sample's sizes, largest first, and starts over. cut_debug, cut_residency: in the sample too.
static void log_sizes(unsigned long frames, unsigned long cut_debug, unsigned long cut_residency) {
    size_count_t s[SIZES];
    os_unfair_lock_lock(&lk);
    memcpy(s, sizes, sizeof s);
    unsigned long rest = sizes_rest, more = 0;
    memset(sizes, 0, sizeof sizes);
    sizes_rest = 0;
    os_unfair_lock_unlock(&lk);
    if (!frames || !s[0].n) return;
    int n = 0;
    while (n < SIZES && s[n].n) n++;
    qsort(s, n, sizeof *s, by_area);
    char out[512] = "";
    for (int i = 0; i < n; i++) {
        const size_t at = strlen(out);
        if (i < SIZES_SHOWN) snprintf(out + at, sizeof out - at, "%s%lux%lu x%.1f", i ? ", " : "", s[i].w, s[i].h, (double)s[i].n / frames);
        else more++, rest += s[i].n;
    }
    if (rest) snprintf(out + strlen(out), sizeof out - strlen(out), ", %lu%s smaller sizes x%.1f", more, n == SIZES ? "+" : "", (double)rest / frames);
    boost_log("boost: render passes per frame: %s; drawable %lux%lu; merges prevented by a debug group %.1f, by a residency set %.1f",
              out, atomic_load(&last_w), atomic_load(&last_h), (double)cut_debug / frames, (double)cut_residency / frames);
}

typedef struct { double t, busy; unsigned long frames, background, cbs, errors, small, merged, conc, splits, cut_debug, cut_residency; slow_t slow; uint32_t ft[FT_BINS]; } snap_t;
static snap_t snap(void) {
    snap_t s;
    s.t = CACurrentMediaTime();
    os_unfair_lock_lock(&lk);
    s.busy = gpu_busy, s.frames = n_frames, s.background = n_background, s.cbs = n_cbs, s.errors = n_errors, s.slow = slow;
    memcpy(s.ft, ft_hist, sizeof s.ft);
    os_unfair_lock_unlock(&lk);
    s.small = atomic_load(&diag_small_passes), s.merged = atomic_load(&diag_merged_passes), s.conc = atomic_load(&diag_concurrent_encoders);
    s.splits = atomic_load(&diag_splits);
    s.cut_debug = atomic_load(&diag_cut_debug), s.cut_residency = atomic_load(&diag_cut_residency);
    return s;
}
// The settings of the layer the game presents on that decide how macOS shows it: once it is fullscreen, and when they change.
static void log_layer(CAMetalLayer *l, bool fullscreen) {
    static NSString *last;
    if (!l || (!last && !fullscreen)) return;
    NSString *now = [NSString stringWithFormat:@"opaque %s, framebufferOnly %s, maximumDrawableCount %lu, displaySyncEnabled %s, pixelFormat %lu, presentsWithTransaction %s, contentsGravity %@",
                     l.opaque ? "yes" : "no", l.framebufferOnly ? "yes" : "no", (unsigned long)l.maximumDrawableCount, l.displaySyncEnabled ? "yes" : "no",
                     (unsigned long)l.pixelFormat, l.presentsWithTransaction ? "yes" : "no", l.contentsGravity];
    if ([now isEqualToString:last]) return;
    last = now;
    boost_log("boost: Metal layer (%s): %s", fullscreen ? "fullscreen" : "windowed", now.UTF8String);
}
static NSWindow *game_window(void) {  // main thread
    for (NSWindow *w in NSApp.windows)
        if (w.isVisible && w.contentView.frame.size.width >= 200) return w;
    return nil;
}
static bool is_fullscreen(NSWindow *w) { return (w.styleMask & NSWindowStyleMaskFullScreen) != 0; }
static void log_window(void) {  // main thread
    NSWindow *w = game_window();
    if (!w) return;
    NSScreen *sc = w.screen;
    const NSUInteger i = sc ? [NSScreen.screens indexOfObject:sc] : NSNotFound;
    boost_log("boost: window %.0fx%.0f points, %s, on display %ld; drawable %lux%lu", w.contentView.frame.size.width,
              w.contentView.frame.size.height, is_fullscreen(w) ? "fullscreen" : "windowed",
              i == NSNotFound ? 0L : (long)i + 1, atomic_load(&last_w), atomic_load(&last_h));
}
// Frame times between two snapshots, each to within 1%. A hitch is a frame over twice the median and over 25 ms.
static void frame_times(char *out, size_t size, const snap_t *a, const snap_t *b) {
    unsigned long total = 0, seen = 0, hitches = 0;
    double median = 0, p99 = 0, worst = 0;
    for (int i = 0; i < FT_BINS; i++) total += b->ft[i] - a->ft[i];
    for (int i = 0; i < FT_BINS; i++) {
        const uint32_t n = b->ft[i] - a->ft[i];
        if (!n) continue;
        const double ms = exp((i + 0.5) / 50);
        seen += n;
        if (!median && seen * 2 >= total) median = ms;
        if (!p99 && seen * 100 >= total * 99) p99 = ms;
        if (median && ms > 2 * median && ms > 25) hitches += n;
        worst = ms;
    }
    if (!total) snprintf(out, size, "no frame times");
    else snprintf(out, size, "frame time median %.1f / 99%% %.1f / worst %.1f ms, %lu hitches", median, p99, worst, hitches);
    const unsigned long bg = b->background - a->background;
    if (bg) snprintf(out + strlen(out), size - strlen(out), " (without %lu frames in the background)", bg);
}
static void log_slow(const snap_t *a, const snap_t *b) {
    const slow_t *x = &a->slow, *y = &b->slow;
    if (y->frames == x->frames) return;
#define SLOW(i) y->with[i] - x->with[i], y->n[i] - x->n[i]
    boost_log("boost: %lu frames over %d ms: %lu made pipelines (%lu), %lu made textures (%lu), %lu read from disk (%lu pages), "
              "%lu decompressed memory (%lu pages), %lu none of these", y->frames - x->frames, SLOW_MS,
              SLOW(MADE_PIPELINES), SLOW(MADE_TEXTURES), SLOW(READ_PAGES), SLOW(DECOMPRESSED), y->none - x->none);
#undef SLOW
}
// Memory by what it is for, as `vmmap` shows it: dirty and compressed pages, by the tag of their region.
enum { TAGS = 256, TAGS_SHOWN = 6 };
static const char *tag_name(int tag) {
    switch (tag) {
        case 0: return "no tag";
        case VM_MEMORY_MALLOC: return "malloc";
        case VM_MEMORY_STACK: return "stacks";
        case VM_MEMORY_DYLIB: return "libraries";
        case VM_MEMORY_IOKIT: return "IOKit";
        case VM_MEMORY_IOSURFACE: return "IOSurface";
        case VM_MEMORY_IOACCELERATOR: return "IOAccelerator";
        case VM_MEMORY_COREGRAPHICS: return "CoreGraphics";
        case VM_MEMORY_LAYERKIT: return "CoreAnimation";
        case VM_MEMORY_AUDIO: return "audio";
        default: return NULL;
    }
}
static unsigned long tag_bytes(unsigned long long bytes[TAGS]) {  // returns the number of regions
    unsigned long regions = 0;
    mach_vm_address_t at = 0;
    natural_t depth = 0;
    for (;;) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t r;
        mach_msg_type_number_t n = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(mach_task_self(), &at, &size, &depth, (vm_region_recurse_info_t)&r, &n) != KERN_SUCCESS) return regions;
        if (r.is_submap) { depth++; continue; }
        const unsigned tag = r.user_tag;
        const bool heap = tag && tag <= VM_MEMORY_MALLOC_PROB_GUARD && tag != VM_MEMORY_ANALYSIS_TOOL;  // malloc has a tag per size class
        if (tag < TAGS) bytes[heap ? VM_MEMORY_MALLOC : tag] += (unsigned long long)(r.pages_dirtied + r.pages_swapped_out) * vm_page_size;
        regions++;
        at += size;
    }
}
// Not on the game's threads: it takes tens of ms. No malloc_zone_statistics here: it makes every thread's malloc wait, 2.6 ms
// measured with 5 GB in use.
static void log_footprint(void) {
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    unsigned long long bytes[TAGS] = {0};
    const unsigned long regions = tag_bytes(bytes);
    const uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    task_vm_info_data_t vi = {0};
    task_figures(&vi, NULL);
    char tags[300] = "";
    for (int i = 0; i < TAGS_SHOWN; i++) {
        int top = 0;
        for (int k = 1; k < TAGS; k++)
            if (bytes[k] > bytes[top]) top = k;
        if (bytes[top] < 5 << 20) break;  // it would say 0.00
        char other[16];
        snprintf(other, sizeof other, "tag %d", top);
        const size_t at = strlen(tags);
        snprintf(tags + at, sizeof tags - at, "%s%s %.2f GB", i ? ", " : "", tag_name(top) ?: other, bytes[top] / 1073741824.0);
        bytes[top] = 0;
    }
    boost_log("boost: footprint by use: graphics %.2f GB; dirty and compressed by tag: %s (%lu regions in %.1f ms)",
              (vi.ledger_tag_graphics_footprint + vi.ledger_tag_graphics_footprint_compressed) / 1073741824.0, tags, regions, (t1 - t0) / 1e6);
}
static void log_memory(void) {
    task_vm_info_data_t vi = {0};
    task_figures(&vi, NULL);
    unsigned long textures, views, cbs;
    unsigned long long bytes;
    passes_kept(&textures, &views, &bytes);
    os_unfair_lock_lock(&lk);
    cbs = n_cbs;
    os_unfair_lock_unlock(&lk);
    boost_log("boost: memory: footprint %.2f GB, compressed %.2f GB, Metal %.2f GB; boost keeps %lu textures (%.1f MB) for %lu views, "
              "command buffers: %ld alive, %ld with boost's state, %ld not committed, %ld on the GPU, small passes: %ld alive",
              vi.phys_footprint / 1073741824.0, vi.compressed / 1073741824.0, gpu.currentAllocatedSize / 1073741824.0, textures,
              bytes / 1048576.0, views, alive(MADE_CB), atomic_load(&diag_states), atomic_load(&diag_cbs_open), (long)(atomic_load(&n_sent) - cbs), atomic_load(&diag_proxies));
}
// what: "health" (since the last health line) or "session". a..b: the whole period (fps, the parts); g: frames and seconds the GPU was sampled.
static void log_health(const char *what, snap_t a, snap_t b, double g_secs, unsigned long g_frames, double g_busy, unsigned long g_cbs) {
    const double secs = b.t - a.t;
    const unsigned long f = b.frames - a.frames;
    if (secs <= 0) return;
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    char gpu[160] = "GPU not sampled";
    if (g_secs > 0 && g_frames)
        snprintf(gpu, sizeof gpu, "GPU %.0f%% busy (%.2f ms per frame, %.1f command buffers per frame, over %.0f s sampled)",
                 100 * g_busy / g_secs, 1000 * g_busy / g_frames, (double)g_cbs / g_frames, g_secs);
    if (!f) {
        boost_log("boost: %s (%.1f min): no frames presented, GPU errors %lu, memory %.1f GB", what, secs / 60, b.errors, footprint_gb());
        return;
    }
    static unsigned long session_most;
    unsigned long most = atomic_exchange(&diag_most_passes, 0);
    session_most = MAX(session_most, most);
    if (!strcmp(what, "session")) most = session_most;
    char ft[200];
    frame_times(ft, sizeof ft, &a, &b);
    boost_log("boost: %s (%.1f min): %.1f fps, %s, %s, small passes %.1f / merged %.1f / concurrent compute %.1f per frame, "
              "splits %lu (%.1f per frame), at most %lu render passes in a command buffer, GPU errors %lu, memory %.1f GB, thermal %s, Low Power Mode %s",
              what, secs / 60, f / secs, ft, gpu, (double)(b.small - a.small) / f, (double)(b.merged - a.merged) / f,
              (double)(b.conc - a.conc) / f, b.splits - a.splits, (double)(b.splits - a.splits) / f, most, b.errors, footprint_gb(), thermal_name(pi.thermalState), pi.lowPowerModeEnabled ? "on" : "off");
    log_slow(&a, &b);
}

static snap_t start_snap, prev_snap;
static double tot_g_secs, tot_g_busy;  // all samples, for the session line
static unsigned long tot_g_frames, tot_g_cbs;
static dispatch_source_t cfg_timer, health_timer;  // kept for the life of the game
static void session_summary(void) {
    static atomic_bool once;
    if (atomic_exchange(&once, true) || !start_snap.t) return;
    log_health("session", start_snap, snap(), tot_g_secs, tot_g_frames, tot_g_busy, tot_g_cbs);
}
// Main queue: samples the GPU for SAMPLE_SECS, then logs the health line for the period since the last one.
static void sample_and_log(void) {
    const snap_t s0 = snap();
    stay_begin();
    atomic_store(&diag_sampling, true);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SAMPLE_SECS * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        atomic_store(&diag_sampling, false);
        const snap_t s1 = snap();
        const double gs = s1.t - s0.t, gb = s1.busy - s0.busy;
        const unsigned long gf = s1.frames - s0.frames, gc = s1.cbs - s0.cbs;
        tot_g_secs += gs, tot_g_busy += gb, tot_g_frames += gf, tot_g_cbs += gc;
        log_health("health", prev_snap, s1, gs, gf, gb, gc);
        log_sizes(gf, s1.cut_debug - s0.cut_debug, s1.cut_residency - s0.cut_residency);
        log_memory();
        log_window();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            log_footprint();
            log_stay();
        });
        prev_snap = s1;
    });
}

static void watch_active(void) {
    atomic_store(&active, !NSApp || NSApp.isActive);
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil
                usingBlock:^(NSNotification *n) { (void)n; atomic_store(&active, true); }];
    [nc addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:nil
                usingBlock:^(NSNotification *n) { (void)n; atomic_store(&active, false); }];
}

void diag_start(boost_settings_t s, bool on) {
    log_mac();
    log_displays("at launch");
    log_libraries();
    log_game(s);
    log_settings_changes();
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        boost_log("boost: thermal state %s", thermal_name(NSProcessInfo.processInfo.thermalState));
    }];
    [nc addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n;
        boost_log("boost: Low Power Mode %s", NSProcessInfo.processInfo.lowPowerModeEnabled ? "on" : "off");
    }];
    [nc addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) { (void)n; log_displays("changed"); }];
    // The game's graphics settings, every 30 seconds (it writes them when they change and when it quits), and its layer's.
    dispatch_source_t cfg = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(cfg, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(cfg, ^{
        log_settings_changes();
        dispatch_async(dispatch_get_main_queue(), ^{ log_layer(game_layer, is_fullscreen(game_window())); });
    });
    dispatch_resume(cfg);
    cfg_timer = cfg;
    if (!on) return;
    watch_active();
    start_snap = prev_snap = snap();
    // The first sample soon after launch (GPU errors show at once), then every HEALTH_EVERY seconds.
    dispatch_source_t h = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(h, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FIRST_SAMPLE * NSEC_PER_SEC)),
                              (uint64_t)(HEALTH_EVERY * NSEC_PER_SEC), NSEC_PER_SEC);
    dispatch_source_set_event_handler(h, ^{ sample_and_log(); });
    dispatch_resume(h);
    health_timer = h;
    atexit(session_summary);
    [nc addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil
                usingBlock:^(NSNotification *n) { (void)n; session_summary(); }];
}

#ifdef DIAG_BENCH
void diag_bench_sampling(bool on) { atomic_store(&diag_sampling, on); }
#endif
