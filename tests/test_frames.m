// Frame times in the health and session lines (src/diag.m): presents at times set here, no GPU.
#include <time.h>
static unsigned long long clock_ns;
#define clock_gettime_nsec_np(c) clock_ns
#include "../src/diag.m"
#undef clock_gettime_nsec_np
#include <stdarg.h>
#include <stdio.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("  FAIL %s:%d %s\n       %s\n", __FILE__, __LINE__, #c, line); failures++; } } while (0)

static char line[1024];
void boost_log(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
}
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
    const char *f = strstr(line, "frame time median ");
    return f && sscanf(f, "frame time median %lf / 99%% %lf / worst %lf ms, %lu hitches", &m, &p, &w, &h) == 4 &&
           fabs(m - median) < 0.02 * median && fabs(p - p99) < 0.02 * p99 && fabs(w - worst) < 0.02 * worst && h == hitches;
}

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
        CHECK(!strncmp(line, "boost: session", 14) && says(10, 27, 60, 6));  // its median is 10: the 27 ms count too
        printf("  ok   session_covers_every_period\n");
    }
    return failures ? 1 : 0;
}
