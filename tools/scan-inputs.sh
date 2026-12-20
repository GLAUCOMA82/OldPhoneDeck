#!/bin/sh
# Finds which DDC input codes this monitor really answers to (VCP 0x60).
# The MSI MD271UL ignores the standard codes it advertises (0x11 0x12 0x0F 0x10) and reports its
# current input as 0x08, so this tries each candidate in turn and watches the reported input.
# It stops at the first code that changes it. Your screen may go black or show another input:
# use the monitor's buttons to return to USB-C if the Mac can't bring it back.
set -u
cd "$(dirname "$0")/.."
DDC="${TMPDIR:-/tmp}/phonedeck-ddc"
[ -x "$DDC" ] || swiftc -O tools/ddc.swift -o "$DDC" || exit 1

current() {   # the reported input as a decimal number, or empty if the monitor didn't answer
  for _ in 1 2 3; do
    # This monitor only answers reads right after a write: re-send the headphone volume (50) first.
    "$DDC" set 50 62 >/dev/null; sleep 0.3
    v=$("$DDC" read 60 | sed -n 's/.*current=\([0-9]*\).*/\1/p')
    [ -n "$v" ] && { echo "$v"; return; }
    sleep 0.5
  done
}

start=$(current)
echo "$(date +%T) monitor reports input ${start:-unreadable}"
[ -n "$start" ] || { echo "Can't read the current input; try again in a few seconds."; exit 1; }

# Small numbers first (the monitor reports 8 with a maximum of 14), then other common USB-C codes.
for code in 1 2 3 4 5 6 7 9 10 11 12 13 14 0 19 27; do
  [ "$code" = "$start" ] && continue
  printf '%s trying %d (0x%02X)... ' "$(date +%T)" "$code" "$code"
  "$DDC" set "$code" 60 >/dev/null
  sleep 3
  now=$(current)
  if [ -n "$now" ] && [ "$now" != "$start" ]; then
    echo "monitor now reports $now: code $code switched it."
    exit 0
  fi
  echo "no change (${now:-unreadable})"
  # An unreadable answer can mean the monitor left this input and stopped listening here.
  [ -z "$now" ] && { echo "The monitor stopped answering after code $code: check whether the screen changed."; exit 2; }
done
echo "No code changed the input."
exit 3
