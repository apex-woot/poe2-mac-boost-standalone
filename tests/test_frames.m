// Frame times, slow frames, render sizes and the Metal layer in the log (src/diag.m): presents at times set here, no GPU.
#include <time.h>
static unsigned long long clock_ns, tick;  // tick: added at each reading
#define clock_gettime_nsec_np(c) (clock_ns += tick)
#include "../src/diag.m"
#undef clock_gettime_nsec_np
#include <stdarg.h>
#include <sys/mman.h>
#include <stdio.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("  FAIL %s:%d %s\n       %s\n", __FILE__, __LINE__, #c, line); failures++; } } while (0)

static char line[1024], all[4096];  // the last line, and all since all was emptied
void boost_log(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    strlcat(all, line, sizeof all);
}
void passes_kept(unsigned long *t, unsigned long *v, unsigned long long *b) { *t = *v = 0, *b = 0; }
static void no_present(id d, SEL s) { (void)d; (void)s; }
static void frames(int n, double ms) {
    for (int i = 0; i < n; i++) {
        clock_ns += (unsigned long long)(ms * 1e6);
        h_present(NSApp, @selector(present));
    }
}
// The line's four figures; the times are kept to within 1%.
static bool says(double median, double p99, double worst, unsigned long hitches) {
    double m, p, w;
    unsigned long h;
    const char *f = strstr(all, "frame time median ");
    const bool ok = f && sscanf(f, "frame time median %lf / 99%% %lf / worst %lf ms, %lu hitches", &m, &p, &w, &h) == 4 &&
           fabs(m - median) < 0.02 * median && fabs(p - p99) < 0.02 * p99 && fabs(w - worst) < 0.02 * worst && h == hitches;
    all[0] = 0;
    return ok;
}

// A colour target that is only a size.
@interface Tex : NSObject
@property NSUInteger width, height;
@end
@implementation Tex
@end
static void sized_pass(NSUInteger w, NSUInteger h, NSUInteger level) {
    Tex *t = [Tex new];
    t.width = w, t.height = h;
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture = (id)t;
    d.colorAttachments[0].level = level;
    diag_pass(d);
}
static void app(NSNotificationName n) { [NSNotificationCenter.defaultCenter postNotificationName:n object:nil]; }

int main(void) {
    @autoreleasepool {
        o_present = (IMP)no_present;
        clock_ns = 5000000000ull;
        const snap_t a = start_snap = snap();
        frames(101, 14);
        frames(2, 27);    // under twice the median
        frames(2, 40);
        frames(1, 60);
        frames(1, 5000);  // a gap: the game wasn't presenting
        frames(10, 14);
        const snap_t b = snap();
        log_health("health", a, b, 0, 0, 0, 0);
        CHECK(says(14, 40, 60, 3));
        printf("  ok   frame_times_of_a_period\n");

        frames(1, 1500);
        frames(300, 10);
        frames(1, 24);  // over twice the median, under 25 ms
        frames(1, 26);
        log_health("health", b, snap(), 0, 0, 0, 0);
        CHECK(says(10, 10, 26, 1));
        printf("  ok   a_new_period_starts_over\n");

        session_summary();
        CHECK(!strncmp(all, "boost: session", 14) && says(10, 27, 60, 6));  // its median is 10: the 27 ms count too
        printf("  ok   session_covers_every_period\n");

        watch_active();
        const snap_t c = snap();
        frames(100, 10);
        app(NSApplicationDidResignActiveNotification);
        frames(200, 33);
        app(NSApplicationDidBecomeActiveNotification);
        frames(1, 33);  // began in the background
        frames(100, 10);
        log_health("health", c, snap(), 0, 0, 0, 0);
        CHECK(says(10, 10, 10, 0) && strstr(line, "0 hitches (without 200 frames in the background)"));
        const snap_t d = snap();
        app(NSApplicationDidResignActiveNotification);
        frames(10, 33);
        app(NSApplicationDidBecomeActiveNotification);
        log_health("health", d, snap(), 0, 0, 0, 0);
        CHECK(strstr(line, "no frame times (without 10 frames in the background)"));
        frames(1, 10);
        printf("  ok   background_frames_apart\n");

        // Splits, and the most passes: a health line's since the one before, a session line's of them all.
        const snap_t s0 = snap();
        frames(10, 10);
        diag_splits += 15, diag_most_passes = 90;
        const snap_t s1 = snap();
        log_health("health", s0, s1, 0, 0, 0, 0);
        CHECK(strstr(line, " per frame, splits 15 (1.5 per frame), at most 90 render passes in a command buffer,"));
        frames(100, 10);
        diag_splits++;
        if (diag_most_passes < 20) diag_most_passes = 20;  // as passes.m does
        log_health("health", s1, snap(), 0, 0, 0, 0);
        CHECK(strstr(line, " per frame, splits 1 (0.0 per frame), at most 20 render passes in a command buffer,"));
        log_health("session", s0, snap(), 0, 0, 0, 0);
        CHECK(strstr(line, " per frame, splits 16 (0.1 per frame), at most 90 render passes in a command buffer,"));
        printf("  ok   splits_and_most_passes\n");

        const snap_t e = snap();
        frames(3, 49);
        made_pipelines += 5;  // in a frame that isn't slow
        frames(1, 40);
        all[0] = 0;
        log_health("health", e, snap(), 0, 0, 0, 0);
        CHECK(!strstr(all, "over 50 ms"));
        made_pipelines += 7;
        made_textures += 2;
        frames(1, 80);
        made_textures += 3;
        frames(1, 60);
        frames(1, 55);
        made_pipelines++;
        app(NSApplicationDidResignActiveNotification);
        frames(1, 90);
        app(NSApplicationDidBecomeActiveNotification);
        made_pipelines++;
        frames(1, 90);
        frames(1, 1200);
        log_health("health", e, snap(), 0, 0, 0, 0);
        unsigned long n = 0, fp = 0, p = 0, ft = 0, t = 0;
        const char *l = strstr(all, "boost: 3 frames over 50 ms");
        CHECK(l && sscanf(l, "boost: %lu frames over 50 ms: %lu made pipelines (%lu), %lu made textures (%lu)", &n, &fp, &p, &ft, &t) == 5);
        CHECK(fp == 1 && p == 7 && ft == 2 && t == 5);
        printf("  ok   slow_frames_by_cause\n");

        // A mapped file whose pages are thrown away and read again: 8 MB, then 160 KB, too little to count.
        const size_t size = 8 << 20;
        FILE *file = tmpfile();
        CHECK(file && !ftruncate(fileno(file), size));
        char *mem = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fileno(file), 0);
        CHECK(mem != MAP_FAILED);
        memset(mem, 1, size);
        frames(1, 10);
        const snap_t g = snap();
        for (int part = 0; part < 2; part++) {
            const size_t some = part ? 160 << 10 : size;
            CHECK(!msync(mem, size, MS_SYNC | MS_INVALIDATE));
            madvise(mem, size, MADV_RANDOM);  // no reading ahead
            for (size_t i = 0; i < some; i += 16384) ((volatile char *)mem)[i];
            frames(1, 80);
        }
        all[0] = 0;
        log_health("health", g, snap(), 0, 0, 0, 0);
        unsigned long pages = 0;
        l = strstr(all, "0 made textures (0), ");
        CHECK(l && sscanf(l, "0 made textures (0), 1 read from disk (%lu pages)", &pages) == 1 && pages >= 500 && pages < 600);
        CHECK(strstr(all, "pages), 1 none of these"));
        munmap(mem, size);
        fclose(file);
        printf("  ok   pages_read_in_a_slow_frame\n");

        // Four threads present, and now and then make a texture: no frame counts one that another did.
        const snap_t th = snap();
        const unsigned long made = made_textures;
        tick = 60000000;
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t k) {
            (void)k;
            for (int i = 0; i < 20000; i++) {
                if (i % 50 == 0) diag_count(&made_textures);
                h_present(nil, @selector(present));
            }
        });
        tick = 0;
        const snap_t done_th = snap();
        CHECK(done_th.slow.frames - th.slow.frames == 80000);
        CHECK(done_th.slow.with[MADE_TEXTURES] - th.slow.with[MADE_TEXTURES] <= made_textures - made);  // at least one made in each
        printf("  ok   presents_on_several_threads\n");

        sized_pass(100, 100, 0);  // outside a sample
        diag_sampling = true;
        last_w = 4000, last_h = 2000;
        for (int i = 0; i < 20; i++) sized_pass(64, 64, 0);
        for (int i = 0; i < 30; i++) sized_pass(4000, 2000, 1);
        for (NSUInteger i = 1; i <= 8; i++) sized_pass(10 * i, 10, 0);
        all[0] = 0;
        log_sizes(10, 5, 20);
        CHECK(strstr(line, "per frame: 2000x1000 x3.0, 64x64 x2.0, 80x10 x0.1, 70x10 x0.1, 60x10 x0.1, 50x10 x0.1, 40x10 x0.1, 30x10 x0.1, "
                           "2 smaller sizes x0.2; drawable 4000x2000; merges prevented by a debug group 0.5, by a residency set 2.0"));
        for (NSUInteger i = 1; i <= SIZES + 6; i++) sized_pass(10, i, 0);  // more than there is room for
        log_sizes(1, 0, 0);
        CHECK(strstr(line, ": 10x64 x1.0,") && strstr(line, "56+ smaller sizes x62.0"));
        all[0] = 0;
        log_sizes(1, 0, 0);
        CHECK(!all[0]);  // it started over
        printf("  ok   render_sizes_of_a_sample\n");

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.opaque = YES;
        log_layer(nil, true);
        log_layer(layer, false);
        CHECK(!all[0]);
        log_layer(layer, true);
        CHECK(!strcmp(line, "boost: Metal layer (fullscreen): opaque yes, framebufferOnly yes, maximumDrawableCount 3, displaySyncEnabled yes, "
                            "pixelFormat 80, presentsWithTransaction no, contentsGravity resize"));
        all[0] = 0;
        log_layer(layer, true);
        CHECK(!all[0]);
        layer.displaySyncEnabled = NO;
        log_layer(layer, false);
        CHECK(strstr(line, "(windowed)") && strstr(line, "displaySyncEnabled no"));
        printf("  ok   layer_in_fullscreen_and_on_change\n");
    }
    return failures ? 1 : 0;
}
