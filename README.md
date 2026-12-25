# WorldSynth

A polyphonic synthesizer for Linux, as a CLAP plugin and as a standalone program. The engine is written in
Zig, the window in Svelte. Nothing has been released yet: sounds, presets and parameters can still change.

## What it does

- **Nine kinds of oscillator, three to a voice**: band-limited analog waves, FM with a free 3x3 matrix, wavetable
  with an editor, granular, spectral, plucked string, phase distortion, formant and sample. Saw, square and
  triangle hold every partial up to 0.42 of the sample rate (18.5 kHz at 44.1 kHz) within 0.05 dB, over the
  keyboard, with nothing else above -90 dB.
- **A spectral oscillator that holds a sound instead of looping it**: a phase vocoder with freeze, blur and shift.
  Frozen, every partial goes on at its own frequency.
- **Eight filters, each by its own circuit or model**: state variable, transistor ladder, diode ladder, Korg 35,
  Sallen-Key, comb, formant and phaser. The diode ladder follows the published analysis of the circuit to
  1e-4 dB; pushed far enough, the ladders ring by themselves, in tune.
- **Four layers, 512 voices between them**, each layer with its own effects in any order and its own output in a
  host.
- **Modulation down to the note**: filter and modulation envelopes, four drawn shapes, MPE, and a step sequencer
  with parameter locks and trig conditions.
- **Any scale**: Scala files (`.scl`, `.kbm`) next to the built-in tunings; glide, pitch bend and key tracking
  follow the tuned pitches.
- **A real-time engine**: the audio thread takes no lock and allocates nothing. PipeWire, JACK and ALSA in the standalone.
  The plugin's window is a process of its own, so that a crash there does not stop the host or the sound.
- **Sound that is measured**: about forty suites in `audio_ears/` play the engine, record it and compare what they
  measure with a target. CI renders eight reference runs and compares them sample by sample.

## Build

Needed: [Zig 0.15.2](https://ziglang.org/download/), [Node.js 26](https://nodejs.org/) with pnpm, and an x86-64
CPU with AVX2 (x86-64-v3). The system libraries, by their names in Debian and Ubuntu:

```bash
sudo apt-get install pkg-config libasound2-dev libjack-jackd2-dev libpipewire-0.3-dev \
  libgtk-3-dev libwebkit2gtk-4.1-dev libcairo2-dev libx11-dev
```

```bash
(cd ui && pnpm install --frozen-lockfile && pnpm run build)
python3 scripts/factory_samples.py fetch
zig build shipped -Doptimize=ReleaseFast
zig-out/bin/worldsynth --ui-path ui/dist
```

The second line downloads the recordings some factory presets play (CC0, 34 MB) and checks them. Without it these
presets lack that part of their sound; all others are complete.

The plugin is `zig-out/lib/worldsynth.clap`. `worldsynth --help` lists the options.

## Test

```bash
zig build compile-tests -Doptimize=ReleaseSafe
zig-out/bin/test --skip-benchmarks
(cd ui && pnpm run check)
```

[CONTRIBUTING.md](CONTRIBUTING.md) says how to propose a change, [docs/presets.md](docs/presets.md) how presets are
kept.

## License

Proprietary, see [LICENSE](LICENSE).
