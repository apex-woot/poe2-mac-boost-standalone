# poe2-mac-boost — GPU performance work for the Path of Exile 2 macOS client.
# The one version number: the library logs it (src/main.m), the app's Info.plist shows it, the disk image is named by it.
VERSION  := 0.1.1
ARCH     := -arch arm64 -mmacosx-version-min=13.0
CFLAGS   := -O2 -g -Wall -Wextra -Werror $(ARCH) -Isrc -DVERSION='"$(VERSION)"'
LIB_SRC  := src/main.m src/settings.m src/hooks.m src/compute.m src/shaderid.m src/passes.m src/metal.m src/notch.m src/notchrec.c src/builds.c src/diag.m
LIB_HDR  := src/log.h src/settings.h src/hooks.h src/compute.h src/shaderid.h src/passes.h src/p2c_kinds.h src/p2c_kernels.h src/metal.h src/notch.h src/notchrec.h src/builds.h src/diag.h
FRAMEWORKS := -framework Foundation -framework Metal -framework AppKit -framework CoreGraphics -framework QuartzCore -framework IOKit
CONTROLLER ?= ../poe2-mac-gamepad
SHARED := app/SteamVDF.h app/SteamVDF.m app/SharedLaunch.h app/SharedLaunch.m scripts/launch.zsh scripts/launch.c tests/test_shared_launch.m tests/test_launcher.sh tests/print_env.c tests/steam_spawn.c

.PHONY: all app standalone dmg test compute-test passes-test smoke launcher-test installer-test standalone-test relaunch-test shared-check clean
all: app

build build/test:
	mkdir -p $@

# The compute kernels that replace small post-processing passes (src/passes.m) are compiled at runtime from this header.
src/p2c_kernels.h: src/p2c_kernels.metal
	python3 -I -c "import sys; L=open(sys.argv[1]).read().split(chr(10)); q=chr(34); b=chr(92); out=['// Generated from src/p2c_kernels.metal (make regenerates it). Compute versions of post-processing pixel shaders.','static const char p2c_kernel_source[] =']+['    '+q+l.replace(b,b+b).replace(q,b+q)+b+'n'+q for l in L]; out[-1]+=';'; open(sys.argv[2],'w').write(chr(10).join(out)+chr(10))" $< $@

# The library, loaded with DYLD_INSERT_LIBRARIES by the shared launcher: the game's files stay untouched.
build/libpoe2boost.dylib: $(LIB_SRC) $(LIB_HDR) | build
	clang $(CFLAGS) -fobjc-arc -fvisibility=hidden -dynamiclib -install_name @rpath/libpoe2boost.dylib \
	    -o $@ $(LIB_SRC) $(FRAMEWORKS)
	codesign -f -s - $@

build/test/test_shared_launch: tests/test_shared_launch.m app/SharedLaunch.m app/SharedLaunch.h app/SteamVDF.m app/SteamVDF.h | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -fobjc-arc -Iapp -o $@ tests/test_shared_launch.m app/SharedLaunch.m app/SteamVDF.m -framework AppKit

build/test/test_settings: tests/test_settings.m src/settings.m src/settings.h | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -fobjc-arc -Isrc -o $@ tests/test_settings.m src/settings.m -framework Foundation

build/test/test_notchrec: tests/test_notchrec.c src/notchrec.c src/notchrec.h | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -Isrc -o $@ tests/test_notchrec.c src/notchrec.c

build/test/test_builds: tests/test_builds.c src/builds.c src/builds.h | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -Isrc -o $@ tests/test_builds.c src/builds.c

build/test/test_frames: tests/test_frames.m src/diag.m src/diag.h src/passes.h src/hooks.m src/hooks.h src/log.h | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -fobjc-arc -Isrc -o $@ tests/test_frames.m src/hooks.m -framework AppKit -framework Metal -framework QuartzCore -framework IOKit

# Load-path smoke test: a hardened host with the game's bundle id must load the library and log it; a host with
# another bundle id must be left alone.
build/test/host_%: tests/fake_host.c | build/test
	printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>' $* > $@.plist
	clang $(ARCH) -o $@ tests/fake_host.c -Wl,-sectcreate,__TEXT,__info_plist,$@.plist
	codesign -f -s - -o runtime --entitlements tests/game-entitlements.plist $@

# Concurrent compute: a hardened game-id host that makes its own compute encoder after the library's Metal start.
build/test/host_compute: tests/host_compute.m | build/test
	printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.GGG.PathOfExile2</string></dict></plist>' > $@.plist
	clang $(ARCH) -fobjc-arc -o $@ tests/host_compute.m -framework Foundation -framework Metal -Wl,-sectcreate,__TEXT,__info_plist,$@.plist
	codesign -f -s - -o runtime --entitlements tests/game-entitlements.plist $@

compute-test: build/libpoe2boost.dylib build/test/host_compute
	@set -e; run() { h=$(CURDIR)/build/test/chome; rm -rf $$h; mkdir -p "$$h/Library/Logs" "$$h/Library/Application Support/poe2-mac-boost"; \
	    if [ -n "$$2" ]; then printf '%s' "$$2" > "$$h/Library/Application Support/poe2-mac-boost/settings.json"; fi; \
	    HOME=$$h CFFIXED_USER_HOME=$$h DYLD_INSERT_LIBRARIES=$(CURDIR)/build/libpoe2boost.dylib build/test/host_compute $$1 >/dev/null; }; \
	    run concurrent ''; echo "  ok   default: game's compute encoder is concurrent"; \
	    grep -q "boost: concurrent compute on" build/test/chome/Library/Logs/poe2-mac-boost.log; \
	    ok=; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do \
	        if grep -q "boost: game build [0-9a-f]\{12\} hasn't been tested with boost yet; boosts run as set" build/test/chome/Library/Logs/poe2-mac-boost.log; then ok=1; break; fi; sleep 0.1; done; \
	    test -n "$$ok"; echo "  ok   unlisted build: warned, named by hash prefix"; \
	    run serial '{"concurrent_compute":false}'; echo "  ok   concurrent_compute off: serial"; \
	    run serial '{"enabled":false}'; echo "  ok   boost off: serial"

# Small passes and pass merging: the replacement kernels build on this GPU, and a game-id host's render passes on a
# queue labelled like the game's come out right with the library on (merged, split, proxied) and off.
build/test/host_kernels: tests/host_kernels.m src/p2c_kernels.h src/p2c_kinds.h | build/test
	printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.GGG.PathOfExile2</string></dict></plist>' > $@.plist
	clang $(ARCH) -Wall -Wextra -Werror -fobjc-arc -Isrc -o $@ tests/host_kernels.m -framework Foundation -framework Metal -framework QuartzCore -Wl,-sectcreate,__TEXT,__info_plist,$@.plist
	codesign -f -s - -o runtime --entitlements tests/game-entitlements.plist $@

# The library with its first sample 1 s after launch, for the log's figures.
build/test/early/libpoe2boost.dylib: $(LIB_SRC) $(LIB_HDR) | build/test
	mkdir -p $(@D)
	clang $(CFLAGS) -DFIRST_SAMPLE=1.0 -DSAMPLE_SECS=2.0 -fobjc-arc -fvisibility=hidden -dynamiclib -o $@ $(LIB_SRC) $(FRAMEWORKS)
	codesign -f -s - $@

passes-test: build/libpoe2boost.dylib build/test/host_kernels build/test/early/libpoe2boost.dylib
	@build/test/host_kernels kernels
	@set -e; log=$(CURDIR)/build/test/phome/Library/Logs/poe2-mac-boost.log; \
	    run() { h=$(CURDIR)/build/test/phome; rm -rf $$h; mkdir -p "$$h/Library/Logs" "$$h/Library/Application Support/poe2-mac-boost"; \
	    if [ -n "$$1" ]; then printf '%s' "$$1" > "$$h/Library/Application Support/poe2-mac-boost/settings.json"; fi; \
	    HOME=$$h CFFIXED_USER_HOME=$$h DYLD_INSERT_LIBRARIES=$(CURDIR)/build/libpoe2boost.dylib build/test/host_kernels passes $$2; }; \
	    echo "  default settings:"; run '' 'early split'; \
	    grep -q "boost: pipeline hooks on" $$log; \
	    grep -q "boost: small passes as compute on" $$log; grep -q "boost: pass merging on (split at 64)" $$log; \
	    echo "  ok   default: pipeline hooks, small passes and pass merging logged on"; \
	    echo "  small_passes and merge_passes off:"; run '{"small_passes":false,"merge_passes":false}' none; \
	    ! grep -q "boost: pipeline hooks on" $$log; \
	    ! grep -q "boost: small passes as compute on" $$log; ! grep -q "boost: pass merging on" $$log; \
	    echo "  ok   both off: none logged"; \
	    echo "  merge_passes off:"; run '{"merge_passes":false}' early; \
	    grep -q "boost: pipeline hooks on" $$log; \
	    grep -q "boost: small passes as compute on" $$log; ! grep -q "boost: pass merging on" $$log; \
	    echo "  ok   merge_passes off: only pipeline hooks and small passes logged on"; \
	    echo "  small_passes off:"; run '{"small_passes":false}' 'none split'; \
	    ! grep -q "boost: pipeline hooks on" $$log; \
	    ! grep -q "boost: small passes as compute on" $$log; grep -q "boost: pass merging on (split at 64)" $$log; \
	    echo "  ok   small_passes off: only pass merging logged on"; \
	    echo "  boost off:"; run '{"enabled":false}' none; \
	    ! grep -q "boost: pipeline hooks on" $$log; echo "  ok   boost off: no device hooks"
	@echo "  uploads on a thread without an autorelease pool:"; build/test/host_kernels pool; \
	    h=$(CURDIR)/build/test/phome; rm -rf $$h; mkdir -p "$$h/Library/Logs" "$$h/Library/Application Support/poe2-mac-boost"; \
	    HOME=$$h CFFIXED_USER_HOME=$$h MallocScribble=1 DYLD_INSERT_LIBRARIES=$(CURDIR)/build/libpoe2boost.dylib build/test/host_kernels pool fixed
	@h=$(CURDIR)/build/test/hhome; rm -rf $$h; mkdir -p "$$h/Library/Logs" "$$h/Library/Application Support/poe2-mac-boost"; echo "  the log's figures:"; \
	    HOME=$$h CFFIXED_USER_HOME=$$h DYLD_INSERT_LIBRARIES=$(CURDIR)/build/test/early/libpoe2boost.dylib build/test/host_kernels health

# The shared launcher script, run against a plain (non-hardened) host that prints its environment.
build/test/print_env: tests/print_env.c | build/test
	clang $(ARCH) -Wall -Wextra -Werror -o $@ tests/print_env.c
	codesign -f -s - $@
build/test/libdummy.dylib: | build/test
	printf 'int poe2_dummy;\n' > build/test/dummy.c
	clang $(ARCH) -dynamiclib -o $@ build/test/dummy.c
	codesign -f -s - $@
# launch.sh: Apple Silicon only, so Steam (which prefers Intel code) runs it natively (scripts/launch.c).
build/launch: scripts/launch.c | build
	clang $(ARCH) -O2 -Wall -Wextra -Werror -o $@ scripts/launch.c

build/test/steam_spawn: tests/steam_spawn.c | build/test
	clang $(ARCH) -Wall -Wextra -Werror -o $@ tests/steam_spawn.c

launcher-test: build/launch build/test/print_env build/test/libdummy.dylib build/test/steam_spawn scripts/launch.zsh tests/test_launcher.sh
	tests/test_launcher.sh

# A temp home for both HOME and CFFIXED_USER_HOME (what NSHomeDirectory follows, e.g. the notch fix looking for the
# game's config), with the notch fix off: never the real home, Steam folder or game.
smoke: build/libpoe2boost.dylib build/test/host_com.GGG.PathOfExile2 build/test/host_com.example.other
	@rm -rf build/test/home && mkdir -p build/test/home/Library/Logs "build/test/home/Library/Application Support/poe2-mac-boost"
	@printf '{"notch":false}' > "build/test/home/Library/Application Support/poe2-mac-boost/settings.json"
	@HOME=$(CURDIR)/build/test/home CFFIXED_USER_HOME=$(CURDIR)/build/test/home DYLD_INSERT_LIBRARIES=$(CURDIR)/build/libpoe2boost.dylib build/test/host_com.example.other >/dev/null
	@test ! -f build/test/home/Library/Logs/poe2-mac-boost.log && echo "  ok   other app: library inactive"
	@HOME=$(CURDIR)/build/test/home CFFIXED_USER_HOME=$(CURDIR)/build/test/home DYLD_INSERT_LIBRARIES=/usr/lib/libz.1.dylib:$(CURDIR)/build/libpoe2boost.dylib \
	    build/test/host_com.GGG.PathOfExile2 | grep -q "now: /usr/lib/libz.1.dylib$$" && echo "  ok   only its own DYLD_INSERT_LIBRARIES entry removed"
	@grep -q "poe2-mac-boost $(VERSION) loaded" build/test/home/Library/Logs/poe2-mac-boost.log && echo "  ok   game host: library loaded and logged"

# The files shared byte for byte with poe2-mac-controller must not drift apart.
shared-check:
	@if [ ! -d "$(CONTROLLER)" ]; then echo "  skip shared-check: $(CONTROLLER) not found"; else \
	    for f in $(SHARED); do cmp -s "$$f" "$(CONTROLLER)/$$f" || { echo "  FAIL shared file differs from $(CONTROLLER): $$f"; exit 1; }; done; \
	    echo "  ok   shared-check: $(words $(SHARED)) shared files identical"; fi

# The app's command line on a temp home and a stand-in Steam folder (never the real ones).
installer-test: build/app-bin build/launch scripts/launch.zsh tests/test_installer.sh
	tests/test_installer.sh

# The standalone client's launcher, with print_env in place of open, on a temp home.
build/test/standalone: scripts/standalone.c | build/test
	clang $(ARCH) -O2 -Wall -Wextra -Werror -DOPEN='"$(CURDIR)/build/test/print_env"' -o $@ scripts/standalone.c -framework CoreFoundation

standalone-test: build/test/standalone build/test/print_env tests/test_standalone.sh
	tests/test_standalone.sh

# The client restarting itself after an update: boost goes with it. A recorder stands in for the real open.
build/test/librecorder.dylib: tests/host_relaunch.m | build/test
	clang $(ARCH) -Wall -Wextra -Werror -fobjc-arc -DRECORDER -dynamiclib -o $@ tests/host_relaunch.m -framework AppKit
	codesign -f -s - $@
build/test/host_relaunch: tests/host_relaunch.m | build/test
	printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.GGG.PathOfExile2</string></dict></plist>' > $@.plist
	clang $(ARCH) -Wall -Wextra -Werror -fobjc-arc -o $@ tests/host_relaunch.m -framework AppKit -Wl,-sectcreate,__TEXT,__info_plist,$@.plist
	codesign -f -s - -o runtime --entitlements tests/game-entitlements.plist $@

relaunch-test: build/libpoe2boost.dylib build/test/librecorder.dylib build/test/host_relaunch tests/test_relaunch.sh
	tests/test_relaunch.sh

test: build/test/test_shared_launch build/test/test_settings build/test/test_notchrec build/test/test_builds build/test/test_frames shared-check smoke compute-test passes-test launcher-test installer-test standalone-test relaunch-test
	build/test/test_shared_launch
	build/test/test_settings
	build/test/test_notchrec
	build/test/test_builds
	build/test/test_frames

# The app (the download): the library and launcher inside; it installs them and sets Steam's launch option. It builds
# the notch record and build list (plain C) with the app, never the library's Metal code.
APP := build/PoE2 Mac Boost.app
APP_SRC := app/main.m app/Installer.m app/SteamVDF.m app/SharedLaunch.m app/AppSettings.m src/notchrec.c src/builds.c
APP_HDR := app/Installer.h app/SteamVDF.h app/SharedLaunch.h app/AppSettings.h src/notchrec.h src/builds.h
build/app-bin: $(APP_SRC) $(APP_HDR) | build
	clang $(ARCH) -O2 -Wall -Wextra -Werror -fobjc-arc -Iapp -Isrc -o $@ $(APP_SRC) -framework AppKit

# The app icon, every size macOS uses, from the logo.
build/AppIcon.icns: assets/logo.png | build
	rm -rf build/AppIcon.iconset && mkdir -p build/AppIcon.iconset
	for s in 16 32 128 256 512; do \
	    sips -z $$s $$s assets/logo.png --out build/AppIcon.iconset/icon_$${s}x$${s}.png >/dev/null; \
	    sips -z $$((s*2)) $$((s*2)) assets/logo.png --out build/AppIcon.iconset/icon_$${s}x$${s}@2x.png >/dev/null; \
	done
	iconutil -c icns -o $@ build/AppIcon.iconset

app: build/libpoe2boost.dylib build/app-bin build/AppIcon.icns app/Info.plist build/launch scripts/launch.zsh
	rm -rf "$(APP)" && mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	sed 's/VERSION/$(VERSION)/g' app/Info.plist > "$(APP)/Contents/Info.plist"
	cp build/app-bin "$(APP)/Contents/MacOS/PoE2 Mac Boost"
	cp build/libpoe2boost.dylib scripts/launch.zsh build/AppIcon.icns "$(APP)/Contents/Resources/"
	cp build/launch "$(APP)/Contents/Resources/launch.sh"
	strip -S "$(APP)/Contents/Resources/libpoe2boost.dylib"  # the shipped copy: no debug symbols (they carry this machine's paths)
	codesign -f -s - "$(APP)/Contents/Resources/libpoe2boost.dylib"
	codesign -f -s - "$(APP)"

# The app for the standalone (not Steam) client: starts the game with the library inside it, installs nothing.
STANDALONE := build/PoE2 Boost (Standalone).app
build/standalone: scripts/standalone.c | build
	clang $(ARCH) -O2 -Wall -Wextra -Werror -o $@ scripts/standalone.c -framework CoreFoundation

standalone: build/libpoe2boost.dylib build/standalone build/AppIcon.icns app/Info.plist
	rm -rf "$(STANDALONE)" && mkdir -p "$(STANDALONE)/Contents/MacOS" "$(STANDALONE)/Contents/Resources"
	sed 's/VERSION/$(VERSION)/g; s/PoE2 Mac Boost/PoE2 Boost (Standalone)/; s/io.github.poe2-mac-boost/&-standalone/' app/Info.plist > "$(STANDALONE)/Contents/Info.plist"
	plutil -insert LSUIElement -bool true "$(STANDALONE)/Contents/Info.plist"
	cp build/standalone "$(STANDALONE)/Contents/MacOS/PoE2 Boost (Standalone)"
	cp build/libpoe2boost.dylib build/AppIcon.icns "$(STANDALONE)/Contents/Resources/"
	strip -S "$(STANDALONE)/Contents/Resources/libpoe2boost.dylib"
	codesign -f -s - "$(STANDALONE)/Contents/Resources/libpoe2boost.dylib"
	codesign -f -s - "$(STANDALONE)"

# The download: a disk image with the app and a link to Applications.
dmg: app
	rm -rf build/dmg && mkdir -p build/dmg && cp -R "$(APP)" build/dmg/ && ln -s /Applications build/dmg/Applications
	hdiutil create -quiet -volname "PoE2 Mac Boost" -srcfolder build/dmg -ov -format UDZO build/PoE2-Mac-Boost-$(VERSION).dmg
	@echo "disk image: build/PoE2-Mac-Boost-$(VERSION).dmg"

clean:
	rm -rf build

# Optional private dev build (dev/ is git-ignored): adds the target `dev`.
-include dev/dev.mk
