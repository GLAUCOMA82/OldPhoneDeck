#!/bin/sh
# Maps this monitor's input codes: sends each candidate code once, records whether the monitor left the
# Mac's input (it stops answering DDC), and waits for it to come back before the next one.
# Watch the screen and note the input name the monitor shows each time it goes black.
set -u
cd "$(dirname "$0")/.."
DDC="${TMPDIR:-/tmp}/phonedeck-ddc"
[ -x "$DDC" ] || swiftc -O tools/ddc.swift -o "$DDC" || exit 1

read_input() {   # this monitor only answers reads right after a write, so re-send the headphone volume first
  "$DDC" set 50 62 >/dev/null 2>&1; sleep 0.3
  "$DDC" read 60 2>/dev/null | sed -n 's/.*current=\([0-9]*\).*/\1/p'
}

home=8   # what the monitor reports while it shows the Mac (USB-C)
for code in ${CODES:-5 6 7 9 10 11 12 13 14}; do
  printf '%s code %2d: ' "$(date +%T)" "$code"
  "$DDC" set "$code" 60 >/dev/null 2>&1
  left=no; t=0
  while [ $t -lt 45 ]; do
    sleep 3; t=$((t + 3))
    v=$(read_input)
    [ "$v" != "$home" ] && left=yes
    [ "$left" = yes ] && [ "$v" = "$home" ] && break
    [ "$left" = no ] && [ $t -ge 9 ] && break   # nothing happened within 9 s
  done
  if [ "$left" = no ]; then echo "no effect"
  elif [ "$v" = "$home" ]; then echo "SWITCHED away, back on the Mac after ${t}s"
  else echo "SWITCHED away and did not come back within 45 s: stopping"; exit 2
  fi
  sleep 3
done
echo "$(date +%T) done"
