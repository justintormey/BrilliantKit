#!/usr/bin/env bash
# Tests the glasses program and the stand-ins, then the Swift code against a
# virtual Halo, a stand-in Gemini and a stand-in ElevenLabs. Needs Python 3.10 or newer. Usage: run.sh [simulator id]
set -euo pipefail
cd "$(dirname "$0")"
VENV="${HALO_VENV:-.venv}"
if [ ! -x "$VENV/bin/pytest" ]; then
    python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || { echo "Needs Python 3.10 or newer as python3."; exit 1; }
    python3 -m venv "$VENV"
    "$VENV/bin/pip" install -q -r requirements.txt
fi
SIM="${1:-$(xcrun simctl list devices available | grep -E '^ +iPhone' | tail -1 | grep -oE '[0-9A-F-]{36}')}"

"$VENV/bin/python" -m pytest -q -p no:cacheprovider

"$VENV/bin/python" bridge.py 18765 & A=$!
"$VENV/bin/python" bridge.py 18766 & B=$!
"$VENV/bin/python" fake_gemini.py 18770 & C=$!
"$VENV/bin/python" fake_elevenlabs.py 18780 & D=$!
trap 'kill $A $B $C $D 2>/dev/null' EXIT
sleep 3
for job in $A $B $C $D; do
    kill -0 $job 2>/dev/null || { echo "A stand-in server did not start. Is its port taken?"; exit 1; }
done

cd ../..
TEST_RUNNER_VIRTUAL_HALO=1 xcodebuild test -scheme BrilliantKit-Package \
    -destination "id=$SIM" -test-timeouts-enabled YES -maximum-test-execution-time-allowance 60 ${DERIVED_DATA:+-derivedDataPath "$DERIVED_DATA"} 2>&1 \
    | grep -E "Test Case .*(failed|skipped)|error:|Executed|TEST (SUCCEEDED|FAILED)"
