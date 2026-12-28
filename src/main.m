// poe2-mac-boost: GPU performance work for the Path of Exile 2 macOS client, loaded into the game with
// DYLD_INSERT_LIBRARIES by the shared launcher. No game file is modified.
//
// Kill switch: turn off "Boost" in the app's Settings window (settings.json).
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <mach-o/dyld.h>
#import "builds.h"
#import "diag.h"
#ifdef BOOST_DEV
#import "dev.h"
#endif
#import "hooks.h"
#import "log.h"
#import "metal.h"
#import "notch.h"
#import "settings.h"

#define GAME_BUNDLE_ID "com.GGG.PathOfExile2"
#ifndef VERSION  // one version for the library and the app: the Makefile passes it
#error "build with make: VERSION comes from the Makefile"
#endif

// ---------- Log ----------
static char log_file[1024];
static pthread_mutex_t log_mu = PTHREAD_MUTEX_INITIALIZER;
void boost_log(const char *fmt, ...) {
    if (!log_file[0]) return;
    pthread_mutex_lock(&log_mu);
    FILE *f = fopen(log_file, "a");
    if (f) {
        time_t now = time(NULL);
        struct tm tm;
        char ts[32];
        strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", localtime_r(&now, &tm));
        fprintf(f, "%s  ", ts);
        va_list ap;
        va_start(ap, fmt);
        vfprintf(f, fmt, ap);
        va_end(ap);
        fputc('\n', f);
        fclose(f);
    }
    pthread_mutex_unlock(&log_mu);
}
static void log_open(void) {
    const char *home = getenv("HOME");
    if (!home) return;
    snprintf(log_file, sizeof log_file, "%s/Library/Logs/poe2-mac-boost.log", home);
    struct stat st;
    if (!stat(log_file, &st) && st.st_size > 512 * 1024) {  // keep it small: start over, keeping the previous one
        char old[1024];
        snprintf(old, sizeof old, "%s/Library/Logs/poe2-mac-boost.old.log", home);
        rename(log_file, old);
    }
}

// Removes this library from DYLD_INSERT_LIBRARIES (colon-separated), leaving other entries such as the Steam
// overlay in place.
static void drop_self_from_env(void) {
    const char *v = getenv("DYLD_INSERT_LIBRARIES");
    Dl_info di;
    if (!v || !dladdr((const void *)drop_self_from_env, &di) || !di.dli_fname) return;
    const char *base = strrchr(di.dli_fname, '/');
    base = base ? base + 1 : di.dli_fname;
    char out[4096] = "", item[1024];
    for (const char *p = v; *p;) {
        size_t n = strcspn(p, ":");
        if (n < sizeof item) {
            memcpy(item, p, n);
            item[n] = 0;
            const char *ib = strrchr(item, '/');
            if (n && strcmp(ib ? ib + 1 : item, base)) {
                if (out[0]) strlcat(out, ":", sizeof out);
                strlcat(out, item, sizeof out);
            }
        }
        p += n + (p[n] == ':');
    }
    if (out[0]) setenv("DYLD_INSERT_LIBRARIES", out, 1);
    else unsetenv("DYLD_INSERT_LIBRARIES");
}

static bool in_game(void) {
    CFBundleRef b = CFBundleGetMainBundle();
    CFStringRef id = b ? CFBundleGetIdentifier(b) : NULL;
    return id && CFStringCompare(id, CFSTR(GAME_BUNDLE_ID), 0) == kCFCompareEqualTo;
}

// The standalone client restarts itself after an update: it opens the new copy, which replaces the installed app and
// opens that. The opened app gets this process's environment with the configuration's on top, so put this library
// back into DYLD_INSERT_LIBRARIES there.
typedef void (*open_app_fn)(id, SEL, NSURL *, NSWorkspaceOpenConfiguration *, id);
static _Atomic(open_app_fn) real_open_app;
static void my_open_app(id self, SEL sel, NSURL *url, NSWorkspaceOpenConfiguration *config, id done) {
    Dl_info di;
    if (config && url && [[NSBundle bundleWithURL:url].bundleIdentifier isEqualToString:@GAME_BUNDLE_ID] &&
        dladdr((const void *)my_open_app, &di) && di.dli_fname && di.dli_fname[0] == '/' && !strchr(di.dli_fname, ':') &&
        !access(di.dli_fname, R_OK)) {  // a missing library would stop the game from starting
        config = [config copy];  // the caller's stays as it is
        NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:config.environment];
        const char *own = getenv("DYLD_INSERT_LIBRARIES");
        NSString *others = env[@"DYLD_INSERT_LIBRARIES"] ?: (own ? @(own) : @""), *lib = @(di.dli_fname);
        env[@"DYLD_INSERT_LIBRARIES"] = others.length ? [NSString stringWithFormat:@"%@:%@", others, lib] : lib;
        config.environment = env;
        boost_log("boost: the game is restarting itself; boost goes with it");
    }
    atomic_load_explicit(&real_open_app, memory_order_acquire)(self, sel, url, config, done);
}

// Hashes the game's executable off the main thread and logs whether this build has been tested. Warning only.
static void check_build(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char exe[2048], label[32];
        uint32_t n = sizeof exe;
        if (_NSGetExecutablePath(exe, &n)) { boost_log("boost: game build unknown hasn't been tested with boost yet; boosts run as set"); return; }
        if (boost_build_known(exe, label)) boost_log("boost: game build %s (validated)", label);
        else boost_log("boost: game build %s hasn't been tested with boost yet; boosts run as set", label);
    });
}

static void __attribute__((constructor)) boot(void) {
    if (!in_game()) return;
    // Loaded twice: the first copy does the work. The mark is the process id, because a restarted game inherits it.
    char pid[16];
    snprintf(pid, sizeof pid, "%d", getpid());
    const char *active = getenv("POE2_BOOST_ACTIVE");
    if (active && !strcmp(active, pid)) return;
    setenv("POE2_BOOST_ACTIVE", pid, 1);
    drop_self_from_env();  // keep this library out of processes the game starts
    log_open();
    boost_log("poe2-mac-boost %s loaded", VERSION);
    const boost_settings_t settings = boost_settings_read(boost_settings_path());
    if (!settings.enabled) {
        notch_start(false);
        boost_log("boost off (Settings)");
        dispatch_async(dispatch_get_main_queue(), ^{ diag_start(settings, false); });
        return;
    }
    boost_swap(NSWorkspace.class, @selector(openApplicationAtURL:configuration:completionHandler:), (IMP)my_open_app, (IMP *)&real_open_app);
    notch_start(settings.notch);  // before the game reads its config
    boost_metal_early(settings);  // now: before the game makes its first textures and pipelines
    dispatch_async(dispatch_get_main_queue(), ^{ boost_metal_start(settings); check_build(); diag_start(settings, true); });
#ifdef BOOST_DEV
    dev_start();  // private dev build only (dev/dev.mk)
#endif
}
