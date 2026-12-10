#!/usr/bin/env bash
# WorldSynth Live Monitor — zeigt VU-Meter, Voices, CPU via WebSocket
# Usage: ./synth-monitor.sh [host:port]
# Default: the appliance of private/site.env, else 127.0.0.1, port 9090

set -euo pipefail

. "$(dirname "$0")/site.sh"   # private/site.env: the machines of the setup
HOST="${1:-${WORLDSYNTH_APPLIANCE_IP:-127.0.0.1}:9090}"
# The engine lets in only who brings its token (#536).
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOKEN="$(cd "$ROOT" && python3 -c 'import sys; from audio_ears.core.engine_token import engine_token; print(engine_token(sys.argv[1]))' "${HOST%%:*}")"

echo "WorldSynth Monitor — ws://$HOST"
echo "Ctrl+C to quit"
echo ""

# Node.js script für binäre WS-Frames
exec node -e '
const ws = new WebSocket("ws://'"$HOST"'/?token='"$TOKEN"'");
ws.binaryType = "arraybuffer";

ws.onopen = () => console.error("[monitor] connected to ws://'"$HOST"'");
ws.onerror = () => { console.error("[monitor] connection failed"); process.exit(1); };
ws.onclose = () => { console.error("[monitor] disconnected"); process.exit(0); };

const BAR_LEN = 40;
function bar(val) {
  const fill = Math.min(BAR_LEN, Math.round(val * BAR_LEN));
  let s = "";
  for (let i = 0; i < BAR_LEN; i++) {
    if (i < fill) s += (i >= BAR_LEN - 4 ? "!" : "#");
    else s += ".";
  }
  return s;
}

function db(val) {
  if (val < 0.00001) return "-inf ";
  return (20 * Math.log10(val)).toFixed(1).padStart(6) + "dB";
}

ws.onmessage = (ev) => {
  if (!(ev.data instanceof ArrayBuffer)) return;
  const f = new Float32Array(ev.data);
  if (f.length < 1029) return; // 4 header + 512 fft + 512 waveform + 1 cpu (+ 16 bytes bitmask)

  const lvl_l = f[0], lvl_r = f[1];
  const pk_l = f[2], pk_r = f[3];
  const cpu = f[1028];

  // FFT peak frequency
  let maxBin = 0, maxMag = 0;
  for (let i = 1; i < 512; i++) {
    if (f[4 + i] > maxMag) { maxMag = f[4 + i]; maxBin = i; }
  }
  const peakHz = (maxBin * 48000 / 1024).toFixed(0);

  process.stdout.write(
    `\r  L[${bar(pk_l)}] ${db(pk_l)}  R[${bar(pk_r)}] ${db(pk_r)}  cpu=${(cpu*100).toFixed(0).padStart(3)}%  fft=${peakHz.padStart(5)}Hz   `
  );
};
'
