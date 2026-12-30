/**
 * Reading a WAV file for the wavetable editor (#539): PCM of 8, 16, 24 and
 * 32 bits, float of 32 and 64, WAVE_FORMAT_EXTENSIBLE, any number of
 * channels (the first is taken), chunks of odd size (padded to even), and
 * the cycle length a wavetable file names in its `clm ` chunk ("<!>2048").
 * The importer assumed 16-bit mono and 2048 samples a cycle: most files
 * came out wrong.
 */
export interface Wav {
  /** The first channel, -1..1. */
  samples: Float32Array;
  sampleRate: number;
  channels: number;
  /** The samples of one cycle, when the file says (`clm ` chunk). */
  cycle: number | null;
}

const FORMAT_PCM = 1;
const FORMAT_FLOAT = 3;
const FORMAT_EXTENSIBLE = 0xfffe;

function tag(view: DataView, at: number): string {
  return String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3));
}

export function parseWav(buffer: ArrayBuffer): Wav | null {
  const view = new DataView(buffer);
  if (buffer.byteLength < 12 || tag(view, 0) !== 'RIFF' || tag(view, 8) !== 'WAVE') return null;
  let format = 0;
  let channels = 0;
  let sampleRate = 0;
  let bits = 0;
  let cycle: number | null = null;
  let data: { at: number; size: number } | null = null;
  let at = 12;
  while (at + 8 <= buffer.byteLength) {
    const id = tag(view, at);
    const size = view.getUint32(at + 4, true);
    const body = at + 8;
    const inside = Math.min(size, buffer.byteLength - body);
    if (id === 'fmt ' && inside >= 16) {
      format = view.getUint16(body, true);
      channels = view.getUint16(body + 2, true);
      sampleRate = view.getUint32(body + 4, true);
      bits = view.getUint16(body + 14, true);
      // The extensible header carries the real format in its subformat GUID.
      if (format === FORMAT_EXTENSIBLE && inside >= 26) format = view.getUint16(body + 24, true);
    } else if (id === 'data') {
      data = { at: body, size: inside };
    } else if (id === 'clm ') {
      const text = new TextDecoder().decode(new Uint8Array(buffer, body, inside));
      const m = /<!>\s*(\d+)/.exec(text);
      if (m) cycle = parseInt(m[1], 10) || null;
    }
    // Chunks are padded to an even size.
    at = body + size + (size & 1);
  }
  if (!data || channels < 1 || !(format === FORMAT_PCM || format === FORMAT_FLOAT)) return null;
  const bytes = bits / 8;
  if (!Number.isInteger(bytes) || bytes < 1) return null;
  const frame = bytes * channels;
  const count = Math.floor(data.size / frame);
  const samples = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    const p = data.at + i * frame; // the first channel of frame i
    let v: number;
    if (format === FORMAT_FLOAT) {
      if (bits === 32) v = view.getFloat32(p, true);
      else if (bits === 64) v = view.getFloat64(p, true);
      else return null;
    } else if (bits === 8) {
      v = (view.getUint8(p) - 128) / 128; // 8-bit PCM is unsigned
    } else if (bits === 16) {
      v = view.getInt16(p, true) / 32768;
    } else if (bits === 24) {
      const raw = view.getUint8(p) | (view.getUint8(p + 1) << 8) | (view.getInt8(p + 2) << 16);
      v = raw / 8388608;
    } else if (bits === 32) {
      v = view.getInt32(p, true) / 2147483648;
    } else {
      return null;
    }
    samples[i] = Math.max(-1, Math.min(1, v));
  }
  return { samples, sampleRate, channels, cycle };
}

/**
 * The first cycle of a file as `length` samples: the cycle the file names,
 * else 2048 when the file is made of such cycles, else the whole file as
 * one cycle; resampled linearly over its period.
 */
export function firstCycle(wav: Wav, length: number): Float32Array {
  const n = wav.samples.length;
  let cycle = wav.cycle ?? (n % 2048 === 0 ? 2048 : n);
  cycle = Math.max(1, Math.min(cycle, n));
  const out = new Float32Array(length);
  for (let i = 0; i < length; i++) {
    const x = (i * cycle) / length;
    const k = Math.floor(x);
    const f = x - k;
    const a = wav.samples[k];
    const b = wav.samples[(k + 1) % cycle];
    out[i] = a + (b - a) * f;
  }
  return out;
}

/**
 * The size of each of the first `count` partials of one cycle, with the sign
 * of its sine part: what the wavetable oscillator plays, a sine series. None
 * is larger than 1; below 1e-4 it is nothing.
 */
export function sineSeries(wave: Float32Array, count: number): number[] {
  const length = wave.length;
  const sizes: number[] = [];
  for (let n = 1; n <= count; n++) {
    let sine = 0;
    let cosine = 0;
    for (let i = 0; i < length; i++) {
      const angle = (2 * Math.PI * n * i) / length;
      sine += wave[i] * Math.sin(angle);
      cosine += wave[i] * Math.cos(angle);
    }
    sizes.push((Math.hypot(sine, cosine) * 2) / length * (sine < 0 ? -1 : 1));
  }
  const largest = Math.max(1, ...sizes.map((v) => Math.abs(v)));
  return sizes.map((v) => (Math.abs(v / largest) < 1e-4 ? 0 : v / largest));
}
