/**
 * The engine's binary metering frame, read without a window or a store, so
 * that a test under Node can read one. Its one definition is in
 * src/io/ws_server.zig (WsApp, METERING_*_AT); the offsets here follow it.
 *
 * A field is only ever added at the end. A frame shorter than today's is that
 * of an older engine: what it does not carry is absent. A frame longer than
 * today's is that of a newer one: what is behind the last field known here is
 * passed over.
 */

export interface MeteringData {
  level: [number, number];     // L/R RMS  (matches Zig level_l, level_r)
  peak: [number, number];      // L/R Peak (matches Zig peak_l, peak_r)
  fft: Float32Array;           // 512 bins (matches Zig fft_bins: [512]f32)
  waveform: Float32Array;      // 512 samples (matches Zig waveform: [512]f32)
  cpu: number;                 // 0.0–1.0 (matches Zig cpu_total: f32)
  activeNotes: Uint8Array;     // 16 bytes = 128-bit bitmask of active MIDI notes
  audioLatencyMs: number;      // Audio output latency (frames queued in the device / sample rate)
  wsRttMs: number;             // WebSocket round-trip time (ping/pong)
  recPhase: number;            // Where the mod recorder stands in its gesture (0 to 1), -1 while nothing plays
  recPhases?: number[];        // The same for each layer, A first (WP-499)
  tempo: number;               // The tempo in effect in the engine, beats a minute; 0 if the engine does not say
  tempoFromHost: boolean;      // The tempo is the host's: the tempo parameter does nothing
  oscWaves?: Float32Array[];   // Two periods of each oscillator of the note played last, 128 values each; absent from an engine that does not send them
  runtime?: RuntimeData;       // What the audio callback measured; absent from an engine that does not send it
  grains?: Float32Array;       // The grains of the newest note: position, octaves, pan, level for each; absent from an engine that does not send them
  stereo?: StereoImage;        // The stereo image of the output; absent from an engine that does not measure it
}

/** What the engine's audio callback measured (metering frame from offset 5696). */
export interface RuntimeData {
  blockFrames: number;   // frames of its last block
  sampleRate: number;    // the engine's rate
  blockNs: number;       // the last block's time
  blockMaxNs: number;    // the longest block since the engine started
  lateBlocks: number;    // blocks that took longer than they had
  deviceXruns: number;   // underruns of the device
  voices: number;        // voices playing
}

/** The stereo image of the last half second (stereo_meter.zig); null when there is none (silence). */
export interface StereoImage {
  correlation: number | null; // -1 (opposite) to +1 (the same in both channels)
  widthDb: number | null;     // side against mid, -60 (mono) to +60 (only side)
}

/** Where the views of the three oscillators begin in a metering frame (ws_server.zig METERING_OSC_SCOPES_AT). */
const OSC_SCOPES_AT = 4160;
/** The values of one view (osc_scope.zig POINTS). */
const OSC_SCOPE_POINTS = 128;
/** Where what the audio callback measured begins (ws_server.zig METERING_RUNTIME_AT), eight u32. */
const RUNTIME_AT = OSC_SCOPES_AT + 3 * OSC_SCOPE_POINTS * 4;
/** Where the grains begin (ws_server.zig METERING_GRAINS_AT): their count (u32), then four f32 each. */
const GRAINS_AT = RUNTIME_AT + 8 * 4;
const GRAIN_FLOATS = 4;
/** The grains a frame has room for (granular.zig MAX_GRAINS). */
const MAX_GRAINS = 64;
/** Where the stereo image begins (ws_server.zig METERING_STEREO_AT): correlation and width in dB, f32 each, NaN when silent. */
const STEREO_AT = GRAINS_AT + 4 + MAX_GRAINS * GRAIN_FLOATS * 4;

/** What the scopes draw: the part of a metering frame that also comes between two of them. */
export type LivePicture = Pick<MeteringData, 'level' | 'peak' | 'fft' | 'waveform'>;
/** The bytes of a picture between two frames: levels, peaks, spectrum and waveform (live_picture.zig SIZE). */
export const LIVE_PICTURE_BYTES = (4 + 512 + 512) * 4;

function pictureOf(f: Float32Array): LivePicture {
  return { level: [f[0], f[1]], peak: [f[2], f[3]], fft: f.subarray(4, 516), waveform: f.subarray(516, 1028) };
}

/** The picture between two metering frames, or null when `data` is none. */
export function readLivePicture(data: ArrayBuffer): LivePicture | null {
  return data.byteLength === LIVE_PICTURE_BYTES ? pictureOf(new Float32Array(data)) : null;
}

/** What the small scopes show: the three oscillators and the grains, in a frame and between two of them. */
export type SmallScopes = Pick<MeteringData, 'oscWaves' | 'grains'>;
/** The bytes of the small scopes between two frames (ws_server.zig SMALL_SCOPES_SIZE): as from OSC_SCOPES_AT, then as from GRAINS_AT. */
export const SMALL_SCOPES_BYTES = 3 * OSC_SCOPE_POINTS * 4 + 4 + MAX_GRAINS * GRAIN_FLOATS * 4;

function oscWavesOf(f: Float32Array, first: number): Float32Array[] {
  return [0, 1, 2].map((osc) => f.subarray(first + osc * OSC_SCOPE_POINTS, first + (osc + 1) * OSC_SCOPE_POINTS));
}

/** The small scopes between two metering frames, or null when `data` is none. */
export function readSmallScopes(data: ArrayBuffer): SmallScopes | null {
  if (data.byteLength !== SMALL_SCOPES_BYTES) return null;
  const f = new Float32Array(data);
  const countAt = 3 * OSC_SCOPE_POINTS;
  const count = Math.min(new DataView(data).getUint32(countAt * 4, true), MAX_GRAINS);
  return { oscWaves: oscWavesOf(f, 0), grains: f.subarray(countAt + 1, countAt + 1 + count * GRAIN_FLOATS) };
}

/** Levels, peaks, spectrum, waveform and the CPU load: less is no metering frame. */
export const METERING_MIN_BYTES = 1029 * 4;

/** What the engine measured, all but the round trip of the connection, or null when `data` is no metering frame. */
export function readMeteringFrame(data: ArrayBuffer): Omit<MeteringData, 'wsRttMs'> | null {
  if (data.byteLength < METERING_MIN_BYTES) return null;
  const f = new Float32Array(data, 0, data.byteLength >> 2);
  // Active notes bitmask starts at byte offset 4116 (after 1029 f32s)
  const activeNotes = data.byteLength >= 4132
    ? new Uint8Array(data, 4116, 16)
    : new Uint8Array(16);
  // Output latency in microseconds (u32 at offset 4132): the device queue, not one period
  const audioLatencyMs = data.byteLength >= 4136
    ? new DataView(data).getUint32(4132, true) / 1000
    : 0;
  const recPhase = data.byteLength >= 4140
    ? new DataView(data).getFloat32(4136, true)
    : -1;
  const saysTempo = data.byteLength >= 4148;
  const tempo = saysTempo ? new DataView(data).getFloat32(4140, true) : 0;
  const tempoFromHost = saysTempo && (new DataView(data).getUint32(4144, true) & 1) !== 0;
  // Where the recorder of each layer stands (WP-499: B to D from offset 4148).
  const recPhases = [recPhase];
  for (let layer = 1; layer < 4; layer++) {
    const at = 4148 + (layer - 1) * 4;
    recPhases.push(data.byteLength >= at + 4 ? new DataView(data).getFloat32(at, true) : -1);
  }
  // What each oscillator plays, from offset 4160.
  let oscWaves: Float32Array[] | undefined;
  if (data.byteLength >= OSC_SCOPES_AT + 3 * OSC_SCOPE_POINTS * 4) {
    oscWaves = oscWavesOf(f, OSC_SCOPES_AT / 4);
  }
  let runtime: RuntimeData | undefined;
  if (data.byteLength >= RUNTIME_AT + 7 * 4) {
    const v = new DataView(data, RUNTIME_AT);
    runtime = {
      blockFrames: v.getUint32(0, true),
      sampleRate: v.getUint32(4, true),
      blockNs: v.getUint32(8, true),
      blockMaxNs: v.getUint32(12, true),
      lateBlocks: v.getUint32(16, true),
      deviceXruns: v.getUint32(20, true),
      voices: v.getUint32(24, true),
    };
  }
  let grains: Float32Array | undefined;
  if (data.byteLength >= GRAINS_AT + 4) {
    const count = new DataView(data).getUint32(GRAINS_AT, true);
    const first = (GRAINS_AT + 4) / 4;
    if (data.byteLength >= (first + count * GRAIN_FLOATS) * 4) grains = f.subarray(first, first + count * GRAIN_FLOATS);
  }
  let stereo: StereoImage | undefined;
  if (data.byteLength >= STEREO_AT + 8) {
    const v = new DataView(data, STEREO_AT);
    const finite = (x: number) => (Number.isFinite(x) ? x : null);
    stereo = { correlation: finite(v.getFloat32(0, true)), widthDb: finite(v.getFloat32(4, true)) };
  }
  return {
    ...pictureOf(f),
    cpu: f[1028],
    activeNotes,
    audioLatencyMs,
    recPhase,
    recPhases,
    tempo,
    tempoFromHost,
    oscWaves,
    runtime,
    grains,
    stereo,
  };
}
