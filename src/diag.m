// Diagnostics for bug reports: see diag.h. Everything here is logged by boost_log; the hooks only count.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <IOKit/IOKitLib.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <math.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#import "diag.h"
#import "hooks.h"
#import "log.h"

_Atomic unsigned long diag_small_passes, diag_merged_passes, diag_concurrent_encoders;

#ifdef BOOST_DEV
#define HEALTH_EVERY 30.0  // dev build: often, to see it work
#define SAMPLE_SECS 5.0
#else
#define HEALTH_EVERY 300.0  // a health line every 5 minutes
#define SAMPLE_SECS 10.0    // GPU time and errors measured for the 10 seconds before it
#endif
#define FIRST_SAMPLE 20.0  // seconds after launch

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
// Frames are counted and timed all the time (one lock per frame). GPU time and GPU errors need a completion handler on each command
// buffer, which costs the game's thread about 3 µs a command buffer (Metal allocates for it), so they are sampled: for
// SAMPLE_SECS every HEALTH_EVERY seconds, and once soon after launch. Averaged, about 0.01% of a frame.

static os_unfair_lock lk = OS_UNFAIR_LOCK_INIT;
static _Atomic bool sampling;
static unsigned long n_frames, n_cbs, n_errors;  // n_cbs, n_errors: in samples only
enum { FT_BINS = 346 };  // frame times from 1 ms to 1 s in steps of 2%: bin = 50 ln(ms)
static uint32_t ft_hist[FT_BINS];
static uint64_t last_present;
static double gpu_busy, gpu_last_end;  // seconds of GPU time in samples (overlaps counted once), end of the latest command buffer
static _Atomic unsigned long last_w, last_h;  // a recent presented drawable's size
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
    if (atomic_load_explicit(&sampling, memory_order_relaxed))
        ((void (*)(id, SEL, id))o_add_done)(cb, @selector(addCompletedHandler:), done);  // the real one, never another hook
    ((void (*)(id, SEL))o_commit)(cb, s);
}
static void count_frame(id drawable) {
    os_unfair_lock_lock(&lk);
    const unsigned long n = n_frames++;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const double ms = (now - last_present) / 1e6;
    if (last_present && ms <= 1000) ft_hist[ms > 1 ? (int)(50 * log(ms)) : 0]++;  // longer: the game wasn't presenting
    last_present = now;
    os_unfair_lock_unlock(&lk);
    if (n % 64 == 0 && [drawable respondsToSelector:@selector(texture)]) {  // the size, now and then
        id<MTLTexture> t = [(id<CAMetalDrawable>)drawable texture];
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

void diag_install(Class c, id<MTLDevice> dev) {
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
    const bool p = dc && boost_swap(dc, @selector(present), (IMP)h_present, &o_present) != NULL;
    if (p) {
        boost_swap(dc, @selector(presentAtTime:), (IMP)h_present_t, &o_present_t);
        boost_swap(dc, @selector(presentAfterMinimumDuration:), (IMP)h_present_d, &o_present_d);
    } else boost_log("boost: diagnostics: frames not counted (no drawable class)");
}

static double footprint_gb(void) {
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint / 1073741824.0 : -1;
}

typedef struct { double t, busy; unsigned long frames, cbs, errors, small, merged, conc; uint32_t ft[FT_BINS]; } snap_t;
static snap_t snap(void) {
    snap_t s;
    s.t = CACurrentMediaTime();
    os_unfair_lock_lock(&lk);
    s.busy = gpu_busy, s.frames = n_frames, s.cbs = n_cbs, s.errors = n_errors;
    memcpy(s.ft, ft_hist, sizeof s.ft);
    os_unfair_lock_unlock(&lk);
    s.small = atomic_load(&diag_small_passes), s.merged = atomic_load(&diag_merged_passes), s.conc = atomic_load(&diag_concurrent_encoders);
    return s;
}
static void log_window(void) {  // main thread
    for (NSWindow *w in NSApp.windows) {
        if (!w.isVisible || w.contentView.frame.size.width < 200) continue;
        NSScreen *sc = w.screen;
        const NSUInteger i = sc ? [NSScreen.screens indexOfObject:sc] : NSNotFound;
        boost_log("boost: window %.0fx%.0f points, %s, on display %ld; drawable %lux%lu", w.contentView.frame.size.width,
                  w.contentView.frame.size.height, (w.styleMask & NSWindowStyleMaskFullScreen) ? "fullscreen" : "windowed",
                  i == NSNotFound ? 0L : (long)i + 1, atomic_load(&last_w), atomic_load(&last_h));
        return;
    }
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
    snprintf(out, size, "frame time median %.1f / 99%% %.1f / worst %.1f ms, %lu hitches", median, p99, worst, hitches);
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
    char ft[120];
    frame_times(ft, sizeof ft, &a, &b);
    boost_log("boost: %s (%.1f min): %.1f fps, %s, %s, small passes %.1f / merged %.1f / concurrent compute %.1f per frame, "
              "GPU errors %lu, memory %.1f GB, thermal %s, Low Power Mode %s",
              what, secs / 60, f / secs, ft, gpu, (double)(b.small - a.small) / f, (double)(b.merged - a.merged) / f,
              (double)(b.conc - a.conc) / f, b.errors, footprint_gb(), thermal_name(pi.thermalState), pi.lowPowerModeEnabled ? "on" : "off");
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
    atomic_store(&sampling, true);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SAMPLE_SECS * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        atomic_store(&sampling, false);
        const snap_t s1 = snap();
        const double gs = s1.t - s0.t, gb = s1.busy - s0.busy;
        const unsigned long gf = s1.frames - s0.frames, gc = s1.cbs - s0.cbs;
        tot_g_secs += gs, tot_g_busy += gb, tot_g_frames += gf, tot_g_cbs += gc;
        log_health("health", prev_snap, s1, gs, gf, gb, gc);
        log_window();
        prev_snap = s1;
    });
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
    // The game's graphics settings, every 30 seconds (it writes them when they change and when it quits).
    dispatch_source_t cfg = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(cfg, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(cfg, ^{ log_settings_changes(); });
    dispatch_resume(cfg);
    cfg_timer = cfg;
    if (!on) return;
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
void diag_bench_sampling(bool on) { atomic_store(&sampling, on); }
#endif
