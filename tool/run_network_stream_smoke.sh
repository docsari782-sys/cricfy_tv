#!/usr/bin/env bash
set -euo pipefail

cd "$GITHUB_WORKSPACE"

MEDIAMTX_PID=""
RTSP_PID=""
RTMP_PID=""
SRT_PID=""
HTTP_PID=""
cleanup() {
  status=$?
  if [[ $status -ne 0 ]]; then
    echo "=== MediaMTX diagnostic log ==="
    tail -n 120 /tmp/mediamtx.log 2>/dev/null || true
    echo "=== RTSP publisher diagnostic log ==="
    tail -n 80 /tmp/rtsp-publisher.log 2>/dev/null || true
    echo "=== RTMP publisher diagnostic log ==="
    tail -n 40 /tmp/rtmp-publisher.log 2>/dev/null || true
    echo "=== SRT publisher diagnostic log ==="
    tail -n 40 /tmp/srt-publisher.log 2>/dev/null || true
  fi
  for pid in "$RTSP_PID" "$RTMP_PID" "$SRT_PID" "$HTTP_PID" "${TRANSPORT_HTTP_PID:-}" "$MEDIAMTX_PID"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  done
}
trap cleanup EXIT

# Configure a publisher-accepting path for the local protocol fixtures.
# Without this, MediaMTX rejects every publisher as "path ... is not configured".
cat >/tmp/mediamtx.yml <<'MEDIAMTX_CONFIG'
paths:
  all_others:
    source: publisher
MEDIAMTX_CONFIG

# Start the local fixture server. This is test-only infrastructure, not video hosting.
 /tmp/mediamtx/mediamtx /tmp/mediamtx.yml >/tmp/mediamtx.log 2>&1 &
MEDIAMTX_PID=$!
sleep 2

# Publish a live RTSP source. MediaMTX also exposes this source as HLS.
ffmpeg -hide_banner -loglevel warning -re \
  -f lavfi -i testsrc2=size=320x180:rate=15 \
  -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -g 15 \
  -an -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/smoke \
  >/tmp/rtsp-publisher.log 2>&1 &
RTSP_PID=$!

# Publish independent sources for the RTMP and SRT protocol playback cases.
ffmpeg -hide_banner -loglevel warning -re \
  -f lavfi -i testsrc2=size=320x180:rate=15 \
  -f lavfi -i sine=frequency=440:sample_rate=44100 \
  -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -g 15 \
  -c:a aac -b:a 64k -f flv rtmp://127.0.0.1:1935/smoke-rtmp \
  >/tmp/rtmp-publisher.log 2>&1 &
RTMP_PID=$!

ffmpeg -hide_banner -loglevel warning -re \
  -f lavfi -i testsrc2=size=320x180:rate=15 \
  -f lavfi -i sine=frequency=440:sample_rate=44100 \
  -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p -g 15 \
  -c:a aac -b:a 64k -f mpegts \
  "srt://127.0.0.1:8890?streamid=publish:smoke-srt&mode=caller" \
  >/tmp/srt-publisher.log 2>&1 &
SRT_PID=$!

# Generate the HTTP video and UDP/RTP transport-stream fixtures.
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i testsrc2=size=320x180:rate=15 \
  -f lavfi -i sine=frequency=440:sample_rate=44100 -t 30 \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac \
  -movflags +faststart /tmp/smoke.mp4
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i testsrc2=size=160x90:rate=10 \
  -f lavfi -i sine=frequency=440:sample_rate=22050 -t 5 \
  -c:v mpeg2video -b:v 120k -maxrate 120k -bufsize 240k \
  -c:a mp2 -b:a 32k -f mpegts /tmp/network-smoke.ts

# The emulator fetches this small fixture at runtime; media bytes never enter
# Flutter, Gradle, or shell command arguments.
python3 tool/network_smoke_http_server.py /tmp/smoke.mp4 --port 8000 >/tmp/http.log 2>&1 &
HTTP_PID=$!
python3 -m http.server 8001 --bind 0.0.0.0 --directory /tmp >/tmp/transport-http.log 2>&1 &
TRANSPORT_HTTP_PID=$!

# Wait for each publisher and validate the server-side fixtures before Android tests.
RTSP_URL="rtsp://127.0.0.1:8554/smoke"
RTMP_URL="rtmp://127.0.0.1:1935/smoke-rtmp"
SRT_URL="srt://127.0.0.1:8890?streamid=read:smoke-srt"
for attempt in $(seq 1 45); do
  if ffprobe -v error -rtsp_transport tcp -read_intervals %+1 "$RTSP_URL" >/dev/null 2>&1; then break; fi
  sleep 1
done
ffprobe -v error -rtsp_transport tcp -read_intervals %+1 "$RTSP_URL" >/dev/null
for attempt in $(seq 1 30); do
  if ffprobe -v error -read_intervals %+1 "$RTMP_URL" >/dev/null 2>&1; then break; fi
  sleep 1
done
ffprobe -v error -read_intervals %+1 "$RTMP_URL" >/dev/null
for attempt in $(seq 1 30); do
  if ffprobe -v error -read_intervals %+1 "$SRT_URL" >/dev/null 2>&1; then break; fi
  sleep 1
done
ffprobe -v error -read_intervals %+1 "$SRT_URL" >/dev/null
curl --retry 20 --retry-connrefused --retry-delay 1 --fail --silent --show-error \
  http://127.0.0.1:8000/smoke.mp4 -o /dev/null
curl --retry 5 --location --fail --silent --show-error \
  http://127.0.0.1:8000/redirect.mp4 -o /dev/null
curl --retry 5 --fail --silent --show-error \
  -H "X-Smoke-Token: cricket-guru-test" http://127.0.0.1:8000/protected.mp4 -o /dev/null
curl --retry 5 --fail --silent --show-error \
  -H "Referer: https://partner.example/watch" \
  -H "User-Agent: CricketGuruSmoke/1.0" \
  http://127.0.0.1:8000/referer.mp4 -o /dev/null
curl --retry 20 --retry-connrefused --retry-delay 1 --fail --silent --show-error \
  http://127.0.0.1:8888/smoke/index.m3u8 -o /tmp/smoke.m3u8

curl --retry 10 --retry-connrefused --retry-delay 1 --fail --silent --show-error \
  http://127.0.0.1:8001/network-smoke.ts -o /dev/null
# Retry only transient Maven/Gradle rate limiting. Real compile or playback
# failures must remain failures and must not be hidden by a blanket retry.
test_log="$(mktemp)"
for attempt in 1 2 3; do
  echo "=== Protocol playback test attempt ${attempt}/3 ==="
  if flutter test integration_test/player_engine_smoke_test.dart \
      -d emulator-5554 2>&1 | tee "$test_log"; then
    rm -f "$test_log"
    exit 0
  else
    test_status=${PIPESTATUS[0]}
  fi

  if ! grep -Eqi '429|Too Many Requests|Received status code 429|status code: 429' "$test_log"; then
    echo "Playback test failed for a non-rate-limit reason; not retrying."
    rm -f "$test_log"
    exit "$test_status"
  fi

  if [[ "$attempt" -eq 3 ]]; then
    echo "Maven/Gradle rate limit persisted after 3 attempts."
    exit "$test_status"
  fi

  delay=$((attempt * 30))
  echo "Maven/Gradle returned HTTP 429; retrying after ${delay}s."
  sleep "$delay"
done
