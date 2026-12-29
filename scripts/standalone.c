// "PoE2 Boost (Standalone)": starts the standalone (not Steam) Path of Exile 2 client with the library in this app's
// Resources, then exits. The target is the client in Application Support: /Applications/Path of Exile 2.app only
// downloads and starts it, and its signature doesn't let it load the library.
#include <CoreFoundation/CoreFoundation.h>
#include <libgen.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef OPEN  // the test build runs a stand-in instead, and shows no alerts
#define OPEN "/usr/bin/open"
#define ALERTS 1
#else
#define ALERTS 0
#endif

static int fail(const char *message) {
    fprintf(stderr, "poe2-mac: %s\n", message);
    CFStringRef s = ALERTS ? CFStringCreateWithCString(NULL, message, kCFStringEncodingUTF8) : NULL;
    CFOptionFlags button;
    if (s) CFUserNotificationDisplayAlert(0, kCFUserNotificationStopAlertLevel, NULL, NULL, NULL, CFSTR("PoE2 Boost"), s, NULL, NULL, NULL, &button);
    return 1;
}

static bool running(const char *program) {
    static pid_t pids[16384];
    char path[PROC_PIDPATHINFO_MAXSIZE];
    const int n = proc_listallpids(pids, sizeof pids);
    for (int i = 0; i < n; i++)
        if (proc_pidpath(pids[i], path, sizeof path) > 0 && !strcmp(path, program)) return true;
    return false;
}

int main(void) {
    char exe[PATH_MAX], real[PATH_MAX], path[PATH_MAX], lib[PATH_MAX], client[PATH_MAX], game[PATH_MAX], env[PATH_MAX + 32];
    uint32_t size = sizeof exe;
    if (_NSGetExecutablePath(exe, &size) || !realpath(exe, real) ||
        snprintf(path, sizeof path, "%s/../Resources/libpoe2boost.dylib", dirname(real)) >= (int)sizeof path || !realpath(path, lib))
        return fail("This app is incomplete: its boost library is missing. Build it again.");
    if (strchr(lib, ':'))  // separates the entries of DYLD_INSERT_LIBRARIES
        return fail("This app can't run from a folder with a colon or slash in its name. Move it to Applications.");
    const char *home = getenv("HOME");
    if (!home || snprintf(client, sizeof client, "%s/Library/Application Support/Path of Exile 2/Path of Exile 2.app", home) >= (int)sizeof client ||
        snprintf(path, sizeof path, "%s/Contents/MacOS/Path of Exile 2", client) >= (int)sizeof path || !realpath(path, game))
        return fail("The standalone Path of Exile 2 client was not found. Start the game once without boost so it can download, then try again.");
    if (running(game))  // open would only bring it to the front, without boost
        return fail("Path of Exile 2 is already running. Quit the game, then start it with Boost again.");
    snprintf(env, sizeof env, "DYLD_INSERT_LIBRARIES=%s", lib);
    execl(OPEN, "open", "-a", client, "--env", env, (char *)NULL);
    return fail("Path of Exile 2 could not be started.");
}
