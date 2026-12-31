#!/bin/sh
# which_run.sh OUT TIMES PICORUBY CRUBY [CASE..]: every case and way of which.rb, the Rubies in turn; one file for each
# run in OUT, and OUT/failed for those that did not end well. Nothing else should run meanwhile.
out=$1; times=$2; pico=$3; cruby=$4; shift 4
here=$(dirname "$0")
[ $# -gt 0 ] || set -- create switch memory wait compute workers beside count hand stream
mkdir -p "$out"
for i in $(seq "$times"); do
  for case; do
    case $case in
    create|memory) ways="fiber task thread ractor" ;;
    switch) ways="fiber pass task thread ractor ractors" ;;
    count) ways="one fiber task thread ractor ractor-lock ractor-own" ;;
    hand) ways="one fiber task thread ractor ractor-move" ;;
    stream) ways="one fiber enumerator task thread ractor" ;;
    *) ways="one fiber task thread ractor" ;;
    esac
    for way in $ways; do
      timeout 60 "$pico" "$here/which.rb" $case $way > "$out/pico.$case.$way.$i" 2>&1 || echo "pico $case $way $i: $?" >> "$out/failed"
      case $way in task|pass|ractor-lock) continue ;; esac # CRuby has no Task and not that gem
      timeout 60 "$cruby" "$here/which.rb" $case $way > "$out/cruby.$case.$way.$i" 2>&1 || echo "cruby $case $way $i: $?" >> "$out/failed"
    done
  done
done
echo end > "$out/end"
