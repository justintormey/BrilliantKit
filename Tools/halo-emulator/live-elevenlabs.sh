#!/usr/bin/env bash
# A real conversation with ElevenLabs through a virtual Halo: a question, a photo
# ("what am I looking at") and a goodbye, spoken by macOS's `say`. Uses your key,
# costs about a minute of ElevenLabs time, and makes the kit's "BrilliantKit" agent
# in your account if it is not there. Run run.sh once first.
# Usage: ELEVENLABS_API_KEY=... Tools/halo-emulator/live-elevenlabs.sh [simulator id]
set -euo pipefail
cd "$(dirname "$0")"
: "${ELEVENLABS_API_KEY:?Set ELEVENLABS_API_KEY}"
VENV="${HALO_VENV:-.venv}"
SIM="${1:-$(xcrun simctl list devices available | grep -E '^ +iPhone' | tail -1 | grep -oE '[0-9A-F-]{36}')}"
LIVE="$(mktemp -d)"
BRIDGE=
trap 'kill $BRIDGE 2>/dev/null; rm -rf "$LIVE"' EXIT

say -o "$LIVE/q1.wav" --data-format=LEI16@16000 "What is the capital of France? Answer in one short sentence."
say -o "$LIVE/q2.wav" --data-format=LEI16@16000 "What am I looking at right now?"
say -o "$LIVE/q3.wav" --data-format=LEI16@16000 "Thanks, that's all. Goodbye."
# The WAV header `say` writes is not always 44 bytes; the test expects plain 44.
for f in q1 q2 q3; do
    "$VENV/bin/python" -I -c 'import sys, wave
r = wave.open(sys.argv[1]); frames = r.readframes(r.getnframes())
w = wave.open(sys.argv[1], "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(frames)' "$LIVE/$f.wav"
done
"$VENV/bin/python" -I -c 'import sys
from PIL import Image, ImageDraw, ImageFont
image = Image.new("RGB", (640, 480), (250, 220, 40))
draw = ImageDraw.Draw(image)
draw.text((120, 190), "BANANA", fill="black", font=ImageFont.load_default(size=96))
draw.ellipse((500, 30, 600, 130), fill=(220, 30, 30))
image.save(sys.argv[1], quality=85)' "$LIVE/photo.jpg"

"$VENV/bin/python" bridge.py 18765 & BRIDGE=$!
sleep 3
kill -0 $BRIDGE 2>/dev/null || { echo "The virtual Halo did not start. Is port 18765 taken?"; exit 1; }
cd ../..
export TEST_RUNNER_ELEVENLABS_LIVE_KEY="$ELEVENLABS_API_KEY" TEST_RUNNER_ELEVENLABS_LIVE_DIR="$LIVE"
xcodebuild test -scheme BrilliantKit-Package -destination "id=$SIM" \
    -only-testing:BrilliantKitTests/ElevenLabsLiveTests ${DERIVED_DATA:+-derivedDataPath "$DERIVED_DATA"} 2>&1 \
    | grep -E "live:|Test Case .*(passed|failed|skipped)|error:|TEST (SUCCEEDED|FAILED)"
