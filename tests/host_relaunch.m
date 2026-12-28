// The standalone client restarts itself through NSWorkspace after an update. Built twice: with -DRECORDER, a library
// loaded before boost that records what an open would have passed on (nothing is ever opened), and a hardened host
// with the game's bundle id that opens argv[1] and prints the DYLD_INSERT_LIBRARIES recorded.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#ifdef RECORDER
NSWorkspaceOpenConfiguration *recorded;
static void record(id self, SEL sel, NSURL *url, NSWorkspaceOpenConfiguration *c, id done) {
    (void)self; (void)sel; (void)url; (void)done;
    recorded = c;
}
static void __attribute__((constructor)) start(void) {
    method_setImplementation(class_getInstanceMethod(NSWorkspace.class, @selector(openApplicationAtURL:configuration:completionHandler:)), (IMP)record);
}
#else
int main(int argc, char **argv) {
    @autoreleasepool {
        NSWorkspaceOpenConfiguration *__strong *recorded = (NSWorkspaceOpenConfiguration *__strong *)dlsym(RTLD_DEFAULT, "recorded");
        if (argc < 2 || !recorded) { puts("no recorder: not opening anything"); return 1; }
        NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
        c.arguments = @[@"--prev-proc-id=1"];
        NSMutableDictionary *env = [@{@"POE_INSTALLED_UPDATE": @"x"} mutableCopy];
        if (argc > 2) env[@"DYLD_INSERT_LIBRARIES"] = @(argv[2]);
        c.environment = env;
        if (getenv("DELETE")) unlink(getenv("DELETE"));  // the library, while the game runs
        [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:@(argv[1])] configuration:c completionHandler:nil];
        NSWorkspaceOpenConfiguration *r = *recorded;
        const bool kept = [r.arguments isEqual:c.arguments] && [r.environment[@"POE_INSTALLED_UPDATE"] isEqual:@"x"] && [c.environment isEqual:env];
        printf("%s %s\n", kept ? "kept" : "CHANGED", [r.environment[@"DYLD_INSERT_LIBRARIES"] ?: @"(unset)" UTF8String]);
    }
    return 0;
}
#endif
