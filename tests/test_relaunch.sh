#!/bin/zsh
# The client restarting itself after an update: boost goes with it (src/main.m). On a temp home, with a recorder in
# place of the real open: nothing is started.
set -u
root=${0:A:h:h}
tmp=${$(mktemp -d):A}; trap 'rm -rf "$tmp"' EXIT
fail=0
check() {  # name, expected, actual
    if [[ $2 == $3 ]]; then print "  ok   $1"; else print "  FAIL $1\n       want: $2\n       got:  $3"; fail=1; fi
}
support="$tmp/home/Library/Application Support/poe2-mac-boost"; log="$tmp/home/Library/Logs/poe2-mac-boost.log"
mkdir -p "$support" "${log:h}"
settings() { print -r -- "$1" > "$support/settings.json"; }
bundle() {  # name, bundle id: an app folder with nothing to run in it
    mkdir -p "$tmp/$1.app/Contents"
    print "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>$2</string></dict></plist>" > "$tmp/$1.app/Contents/Info.plist"
}
bundle game com.GGG.PathOfExile2; bundle other com.example.other
recorder="$root/build/test/librecorder.dylib"; lib="$tmp/libpoe2boost.dylib"; cp $root/build/libpoe2boost.dylib "$lib"
relaunch() {  # library, app, the DYLD_INSERT_LIBRARIES the game passes on itself
    HOME=$tmp/home CFFIXED_USER_HOME=$tmp/home DYLD_INSERT_LIBRARIES=$recorder:$1 \
        $root/build/test/host_relaunch "$tmp/$2.app" ${3:+$3} 2>&1
}

settings '{"notch":false}'
check "the game gets the library, after the ones in its own environment" "kept $recorder:$lib" "$(relaunch $lib game)"
check "logged" 1 "$(grep -c 'boost: the game is restarting itself; boost goes with it' $log)"
check "libraries the game passes on stay" "kept /usr/lib/libz.1.dylib:$lib" "$(relaunch $lib game /usr/lib/libz.1.dylib)"
check "restarted game (inherits the first one's mark): boost loads" "kept $recorder:$lib" "$(POE2_BOOST_ACTIVE=$$ relaunch $lib game)"
rm $log; cp $lib $tmp/copy.dylib; relaunch $lib:$tmp/copy.dylib game > /dev/null
check "loaded twice in one game: one copy works" 1 "$(grep -c ' loaded$' $log)"
check "another app is left alone" "kept (unset)" "$(relaunch $lib other)"
settings '{"enabled":false}'
check "boost off: left alone" "kept (unset)" "$(relaunch $lib game)"
settings '{"notch":false}'
check "library deleted while the game runs: left alone" "kept (unset)" "$(DELETE=$lib relaunch $lib game)"
exit $fail
