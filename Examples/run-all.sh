#!/bin/bash
# Runs every example that the virtual Halo can run, each against a fresh emulator.
# Needs Tools/halo-emulator set up (its run.sh makes the venv). Waits are cut to a
# tenth with EXAMPLES_TIME_SCALE. Exits non-zero if any example fails.
set -u
cd "$(dirname "$0")"
EMU=../Tools/halo-emulator
PORT=${PORT:-18765}
export EXAMPLES_TIME_SCALE=${EXAMPLES_TIME_SCALE:-0.1}
swift build -q || exit 1
BIN=$(swift build --show-bin-path)/brilliant-examples
EXAMPLES=$("$BIN" list | awk '/^  / && !/\(real glasses\)/ {print $1}')
failed=()
for example in $EXAMPLES; do
    (cd "$EMU" && exec .venv/bin/python -u bridge.py "$PORT") > "/tmp/brilliant-examples-bridge.log" 2>&1 &
    bridge=$!
    for _ in $(seq 50); do nc -z 127.0.0.1 "$PORT" 2>/dev/null && break; sleep 0.1; done
    echo "=== $example"
    feeder=""
    if [ "$example" = multi_tap ] || [ "$example" = tap ] || [ "$example" = callback_error ]; then
        # Nobody taps the virtual Halo: tap it through its control port.
        (for kind in single double triple single double triple; do
            sleep 0.8; echo "{\"tap\": \"$kind\"}" | nc -w 1 127.0.0.1 $((PORT + 1000)) > /dev/null
        done) &
        feeder=$!
    fi
    if [ "$example" = audio_clip ]; then
        # A second of 8 kHz 16-bit sound for the virtual microphone.
        (sleep 4; python3 -c 'import base64,json,math,struct; print(json.dumps({"mic": base64.b64encode(struct.pack("<8000h", *[int(8000*math.sin(i/8)) for i in range(8000)])).decode()}))' \
            | nc -w 1 127.0.0.1 $((PORT + 1000)) > /dev/null) &
    fi
    if [ "$example" = wake_on_audio ]; then
        # The frame app goes to standby: tap to wake it, then give the microphone sound.
        (sleep 6; echo '{"wake": "tap"}' | nc -w 1 127.0.0.1 $((PORT + 1000)) > /dev/null
         sleep 0.5; python3 -c 'import base64,json,math,struct; print(json.dumps({"mic": base64.b64encode(struct.pack("<8000h", *[int(8000*math.sin(i/8)) for i in range(8000)])).decode()}))' \
            | nc -w 1 127.0.0.1 $((PORT + 1000)) > /dev/null) &
    fi
    if [ "$example" = audio_duplex_sprites ]; then
        # The microphone streams LC3 here: feed it LC3 frames (the speaker clip's) every half second.
        (for _ in $(seq 16); do sleep 0.5
            python3 -c 'import base64,json; print(json.dumps({"mic": base64.b64encode(open("Sources/brilliant-examples/Audio/female_w1_8k_s16.lc3","rb").read()[:4000]).decode()}))' \
                | nc -w 1 127.0.0.1 $((PORT + 1000)) > /dev/null
        done) &
    fi
    scale=$EXAMPLES_TIME_SCALE
    [ "$example" = audio_clip ] && scale=1  # record for the full 5 seconds, so the sound lands inside
    if ! EXAMPLES_TIME_SCALE=$scale "$BIN" "$example" --emulator "$PORT" 3; then failed+=("$example"); fi
    [ -n "$feeder" ] && kill "$feeder" 2>/dev/null
    kill "$bridge" 2>/dev/null; wait "$bridge" 2>/dev/null
done
echo
if [ ${#failed[@]} -gt 0 ]; then echo "FAILED: ${failed[*]}"; exit 1; fi
echo "All examples ran."
