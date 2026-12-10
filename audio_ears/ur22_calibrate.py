#!/usr/bin/env python3
"""UR22 Loopback Kalibrierung — Dauerton + Live-Pegel."""
import subprocess, sys, json, signal, time, os
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from audio_ears.core import site as _site
APPLIANCE = _site.APPLIANCE_NAME
TARGET_RMS = -18.0
TOLERANCE = 2.0
BAR_WIDTH = 50

# Deploy analyze script once
subprocess.run(["ssh", APPLIANCE, "cat > /tmp/_cal_analyze.py"], input="""
import numpy as np, json, sys
data = np.fromfile('/tmp/_cal.raw', dtype=np.uint8)
n = len(data)//3; raw = data[:n*3].reshape(-1,3)
s = (raw[:,0].astype(np.int32)|(raw[:,1].astype(np.int32)<<8)|(raw[:,2].astype(np.int32)<<16))
s[s>=0x800000] -= 0x1000000
f = s.astype(np.float64)/(2**23)
L,R = f[0::2], f[1::2]
json.dump({
  "rms_l": float(20*np.log10(np.sqrt(np.mean(L**2))+1e-30)),
  "rms_r": float(20*np.log10(np.sqrt(np.mean(R**2))+1e-30)),
  "peak_l": float(20*np.log10(np.max(np.abs(L))+1e-30)),
  "peak_r": float(20*np.log10(np.max(np.abs(R))+1e-30)),
}, sys.stdout)
""", text=True, timeout=5, capture_output=True)

# Connect to engine and start sustained tone
import yaml
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data', 'fixtures.yaml')) as f:
    fixture = yaml.safe_load(f)['worldsynth']

import websocket
from audio_ears.core.engine_token import ws_url  # the engine's token (#536)
ws = websocket.create_connection(ws_url(_site.APPLIANCE_ENGINE_HOST, 9090))

def p(name, val):
    pid = fixture[name] if isinstance(name, str) else name
    ws.send(json.dumps({"cmd": "set_param", "id": pid, "val": val}))
    time.sleep(0.02)

# Setup: Saw, full level, filter open, full sustain
p("osc_engine", 1)        # Saw
p("osc_level", 1.0)
p("osc2_level", 0.0)
p("osc3_level", 0.0)
# The target of -18 dBFS at the interface was set with this tone when a
# voice was 9.1 dB louder (#444). The tone is brought back to that level with
# the master volume (which goes up to 4 now), so that the target still
# means the same setting of the hardware. Without this the tool reads "ZU
# LEISE" and asks for 9 dB more gain at the interface: a full chord would
# clip its inputs then.
from audio_ears.core.levels import VOICE_LEVEL_GAIN
p("master_volume", 0.8 / VOICE_LEVEL_GAIN)
p("filter_type", 0)       # SVF
p("filter_cutoff", 20000) # open
p("filter_resonance", 0)
p("filter_drive", 0)
p("env_attack", 0.005)
p("env_decay", 0.0)
p("env_sustain", 1.0)
p("env_release", 2.0)
p(51, 0.0)                # LFO off
p(52, 0.0)
time.sleep(0.3)

# Note ON — stays on until Ctrl+C
ws.send(json.dumps({"cmd": "note_on", "id": 69, "val": 100}))
time.sleep(0.5)
print("  Dauerton laeuft (Saw A4). Hoerst du ihn?")

def cleanup(*_):
    ws.send(json.dumps({"cmd": "note_off", "id": 69}))
    ws.send(json.dumps({"cmd": "silence"}))
    time.sleep(0.1)
    ws.close()
    print("\n  Ton gestoppt.")
    sys.exit(0)
signal.signal(signal.SIGINT, cleanup)

def measure():
    r = subprocess.run(
        ["ssh", APPLIANCE,
         "arecord -D hw:UR22 -f S24_3LE -c 2 -r 48000 -d 1 -t raw /tmp/_cal.raw > /dev/null 2>&1"
         " && python3 /tmp/_cal_analyze.py"],
        timeout=15, capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        return None
    return json.loads(r.stdout)

def render_bar(label, rms, peak):
    lo, hi = -60.0, 0.0
    W = BAR_WIDTH
    def pos(db): return max(0, min(W, int((db - lo) / (hi - lo) * W)))
    tgt_l, tgt_r = pos(TARGET_RMS - TOLERANCE), pos(TARGET_RMS + TOLERANCE)
    rms_p, peak_p = pos(rms), pos(peak)
    chars = [' '] * W
    for i in range(tgt_l, min(tgt_r + 1, W)): chars[i] = '·'
    for i in range(rms_p): chars[i] = '█'
    if 0 <= peak_p < W: chars[peak_p] = '|'
    if rms < -50:       color, tag = "\033[90m", "KEIN SIGNAL"
    elif peak > -1:     color, tag = "\033[91m", "CLIP!!"
    elif abs(rms - TARGET_RMS) <= TOLERANCE: color, tag = "\033[92m", "OK"
    elif rms > TARGET_RMS + TOLERANCE:       color, tag = "\033[93m", "ZU LAUT"
    else:               color, tag = "\033[93m", "ZU LEISE"
    return f"  {color}{label:10s} [{''.join(chars)}] {rms:+6.1f}dB  {tag}\033[0m"

print("\n  UR22 LOOPBACK KALIBRIERUNG")
print("  ══════════════════════════════════════════════════════════════")
print(f"  Ziel: alle Balken im Bereich ·· ({TARGET_RMS-TOLERANCE:.0f} bis {TARGET_RMS+TOLERANCE:.0f} dBFS)")
print(f"  Ctrl+C wenn fertig.\n")

while True:
    m = measure()
    if m is None:
        print("  \033[91m  Messfehler\033[0m\n")
        continue

    rl, rr, pl, pr = m["rms_l"], m["rms_r"], m["peak_l"], m["peak_r"]
    out_rms, out_peak = (rl + rr) / 2, max(pl, pr)
    print(render_bar("OUTPUT", out_rms, out_peak))
    print(render_bar("INPUT L", rl, pl))
    print(render_bar("INPUT R", rr, pr))

    if rl < -50 and rr < -50:
        print(f"  \033[93m  >>> OUTPUT aufdrehen\033[0m")
    elif abs(out_rms - TARGET_RMS) > TOLERANCE:
        diff = TARGET_RMS - out_rms
        print(f"  \033[93m  >>> OUTPUT {'auf' if diff > 0 else 'runter'}drehen ({abs(diff):.0f}dB)\033[0m")
    elif abs(rl - rr) > 0.5:
        q = "INPUT L" if rl < rr else "INPUT R"
        print(f"  \033[93m  >>> {q} aufdrehen (Delta {abs(rl-rr):.1f}dB)\033[0m")
    else:
        print(f"  \033[92m  >>> PERFEKT! Delta {abs(rl-rr):.1f}dB — Ctrl+C\033[0m")
    print()
