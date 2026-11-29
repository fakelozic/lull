#!/bin/sh
# Memory checks the C and C++ way, on private, invisible servers: Valgrind memcheck on both
# processes, ThreadSanitizer, and glibc's malloc checks. Reads the reports and fails on any finding.
# Usage: scripts/memory-check.sh [memcheck] [tsan] [malloc]   (default: all three; memcheck takes ~45 min)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
modes=${*:-malloc tsan memcheck}
base=.zig-cache/memory
mkdir -p "$base"
# For a baseline x86-64 (AVX2): built for this CPU, LLVM uses instructions such as GFNI that
# Valgrind can't run, and it kills the program at the first one.
zig build -Doptimize=ReleaseSafe -Dstrip=false -Dcpu=x86_64_v3 --prefix "$base/safe"
case " $modes " in *" tsan "*) zig build -Doptimize=ReleaseSafe -Dstrip=false -Dsanitize-thread=true --prefix "$base/tsan" ;; esac
failed=0
for mode in $modes; do
  out=$base/out-$mode
  rm -rf "$out"; mkdir -p "$out"
  bin=/lull/$base/safe/bin/lull
  [ "$mode" = tsan ] && bin=/lull/$base/tsan/bin/lull
  echo "== $mode"
  scripts/window-sandbox.sh "$out" /usr/bin/python3 /lull/tests/e2e/memory.py "$mode" "$bin" || failed=1
  echo "exit code of lull: $(cat "$out/exit-code" 2>/dev/null || echo none)"
  [ "$(cat "$out/exit-code" 2>/dev/null)" = 0 ] || failed=1
  case $mode in
  memcheck)
    for log in "$out"/valgrind-*.log; do
      summary=$(grep -h "ERROR SUMMARY" "$log" | tail -1)
      if [ -z "$summary" ]; then
        # Killed with SIGKILL by the scenario (a crashed window), so Valgrind wrote no summary.
        # It passes only if it reported nothing before it died.
        if grep -qE "Invalid (read|write|free)|uninitialised|Mismatched|Syscall param|Jump to|overlap|Process terminating" "$log"; then
          summary="errors before it was killed"; failed=1
        else summary="killed by the test, no errors before"; fi
      else
        case $summary in *" 0 errors"*) ;; *) failed=1 ;; esac
        # Death by a signal (or an instruction Valgrind can't run) still says "0 errors".
        if grep -q "Process terminating" "$log"; then summary="$summary, but it died by a signal"; failed=1; fi
      fi
      echo "  $(basename "$log"): $(head -c 300 "$log" | grep -o 'Command: .*' | cut -c1-70) -- $summary"
    done
    # A window that never started under the tool would pass unchecked.
    windows=$(grep -l -- "--window" "$out"/valgrind-*.log 2>/dev/null | wc -l)
    echo "  window processes checked: $windows"
    [ "$windows" -gt 0 ] || failed=1 ;;
  tsan)
    reports=$(cat "$out"/tsan.* 2>/dev/null | grep -c "WARNING: ThreadSanitizer" || true)
    echo "  ThreadSanitizer warnings: $reports"
    [ "$reports" = 0 ] || failed=1 ;;
  malloc)
    if grep -qiE "malloc|free\(\)|corrupt|double free|panic" "$out/lull.out"; then
      grep -iE "malloc|free\(\)|corrupt|double free|panic" "$out/lull.out" | head -5; failed=1
    else echo "  glibc found no heap damage"; fi ;;
  esac
done
exit $failed
