#!/usr/bin/env bash
# run_loopback.sh — build + run the on-box bridge loopback proof.
#
# Starts the OpenAI Realtime stand-in (oa_mock) in its OWN process (separate
# swarmrt VM — required; see RUNBOOK "in-VM connect" gap), then runs the REAL
# voice-agent Server + Bridge with a mock Telnyx caller, and asserts the full
# Telnyx -> bridge -> OpenAI -> Telnyx audio loop + barge-in.
#
# No creds, no TLS build needed. Exit 0 = loop verified, non-zero = failed.

set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SWC="${SWC:-/Users/sky/swarmrt/bin/swc}"
export SW_QUIET=1

mkdir -p "$HERE/bin"

echo "building oa_mock + loopback..."
"$SWC" build "$HERE/src/oa_mock.sw"   -o "$HERE/bin/oa_mock"  >/dev/null 2>&1 || { echo "FAIL: oa_mock build"; exit 2; }
"$SWC" build "$HERE/src/loopback.sw"  -o "$HERE/bin/loopback" >/dev/null 2>&1 || { echo "FAIL: loopback build"; exit 2; }

# start the OpenAI stand-in in its own VM
"$HERE/bin/oa_mock" >/tmp/va_oa_mock.log 2>&1 &
OA_PID=$!
trap 'kill $OA_PID 2>/dev/null' EXIT

# wait for it to bind :8091
for i in $(seq 1 20); do
  if grep -q "listening" /tmp/va_oa_mock.log 2>/dev/null; then break; fi
  perl -e 'select(undef,undef,undef,0.1)'
done

echo "running loopback (real Server + real Bridge, oa_mock external)..."
# loopback parks at the end (the report process calls sys_exit); bound it.
perl -e 'alarm 15; exec @ARGV or die' "$HERE/bin/loopback" 2>&1 | grep -v "^\[SwarmRT\]"
RC=${PIPESTATUS[0]}

echo ""
echo "(oa_mock log: /tmp/va_oa_mock.log)"
exit "$RC"
