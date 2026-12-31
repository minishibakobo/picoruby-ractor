#!/bin/sh
# run.sh PICORUBY: the tests of the gems that the build has, with picoruby-picotest-parallel
export RUBY="$1"
tmp=$(mktemp -d)
"$RUBY" "$(dirname "$0")/run.rb" "$tmp" > "$tmp/log" 2>&1
bad=$?
if [ $bad = 0 ]; then sed '1,/^== report$/d' "$tmp/log"; else cat "$tmp/log"; fi
exit $bad
