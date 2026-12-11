#!/usr/bin/env bash
# Check AcoustID keys against the live AcoustID API (keys read hidden, never stored).
# DroppedNeedle has no built-in test and only returns the keys masked.
set -u
read -rsp "AcoustID application key: " APP; echo
read -rsp "AcoustID user key (Enter to skip): " USR; echo
check() {
  local out; out=$(curl -s -m 15 "https://api.acoustid.org/v2/lookup?format=json&trackid=$(cat /proc/sys/kernel/random/uuid)&$1")
  case "$out" in
    *'"status": "ok"'*|*'"status":"ok"'*) echo "  OK";;
    *) echo "  FAILED: $out";;
  esac
}
echo "application key:"; check "client=$APP"
if [ -n "$USR" ]; then echo "application + user key:"; check "client=$APP&user=$USR"; fi
unset APP USR
