#!/bin/zsh
# The standalone client's launcher (scripts/standalone.c) on a temp home with a stand-in client. The build under test
# runs build/test/print_env instead of open and shows no alerts: nothing real is started.
set -u
root=${0:A:h:h}
tmp=${$(mktemp -d):A}; trap 'rm -rf "$tmp"' EXIT
fail=0
check() {  # name, expected, actual
    if [[ $2 == $3 ]]; then print "  ok   $1"; else print "  FAIL $1\n       want: $2\n       got:  $3"; fail=1; fi
}
app="$tmp/with space/Boost.app/Contents"
client="$tmp/home/Library/Application Support/Path of Exile 2/Path of Exile 2.app"
game="$client/Contents/MacOS/Path of Exile 2"
mkdir -p "$app/MacOS" "$app/Resources" "${game:h}"
cp $root/build/test/standalone "$app/MacOS/launcher"
launch() { HOME=$tmp/home "$app/MacOS/launcher" 2>&1; }
refuses() {  # name, words in the message: exits 1 and opens nothing
    local out rc; out=$(launch); rc=$?
    check "$1: refused, status 1" "1 yes no" "$rc $([[ $out == *$2* ]] && print yes || print no) $([[ $out == *ARGS=* ]] && print yes || print no)"
}

refuses "no library in the app" "library is missing"
touch "$app/Resources/libpoe2boost.dylib"
refuses "no client" "client was not found"

print '#include <stdio.h>\n#include <unistd.h>\nint main(void) { puts("up"); fflush(stdout); alarm(30); pause(); }' | clang -arch arm64 -x c -o "$game" -
check "opens the client with the library" "ARGS=-a|$client|--env|DYLD_INSERT_LIBRARIES=$app/Resources/libpoe2boost.dylib" "$(launch | grep '^ARGS=')"

"$game" > $tmp/up & pid=$!
until [[ -s $tmp/up ]] || ! kill -0 $pid 2>/dev/null; do sleep 0.05; done
refuses "client already running" "already running"
kill $pid

mv "$tmp/with space" "$tmp/with:colon"; app="$tmp/with:colon/Boost.app/Contents"
refuses "colon in the app's path" "colon"
exit $fail
