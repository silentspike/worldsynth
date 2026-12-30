# Presets

How WorldSynth keeps, checks and ships its sounds.
The authoritative descriptions live in the code; this page points to them.

| Topic | Source of truth |
|---|---|
| File format, version 3, migration rules | `src/presets/format.zig` (header comment) |
| Older files (CLAP state `.wsp`, `.fb`) and their upgrade | `src/presets/convert.zig` |
| Categories, tags, engine families, factory naming scheme | `src/presets/taxonomy.zig` |
| User and factory banks, save, load, list, upgrade | `src/io/preset_library.zig` |
| The character of a saved or imported preset, measured beside the save | `src/io/preset_measure.zig` (header comment), `src/presets/sound_meta.zig` |
| Loudness (ITU-R BS.1770-4) and true peak | `src/presets/loudness.zig` |
| Checks, limits, comparison with a reference | `src/presets/check.zig` |
| Sound files a preset names: valid names, where they are looked for | `src/presets/sample_names.zig` |
| Offline rendering, phrases per category | `src/presets/render.zig` |
| Character of a sound (brightness, warmth, movement, richness, attack; width and modulation rate for the gate) | `src/presets/character.zig` |
| Semantic search and "similar" in the browser | `ui/src/lib/stores/presetSemantic.ts` |
| The tool | `src/presets_main.zig` (`worldsynth-presets help`) |
| Release gate of a bank: range per category, mono, duplicates, coverage | `tools/presets/bank_gate.py`; tests `test_bank_gate.py` |

## Layout

```
presets/
  factory/            the factory bank, installed to share/worldsynth/presets/factory
                      (a release ships it as factory/ beside the program and the plugin)
    init/             init-<engine>.wsp, one starting point per engine
    subtractive/ fm/ wavetable/ granular/ spectral/ physical/
    phase-distortion/ formant/ sample/ neural/ genetic/
                      <code>-<category>-<name>-<nnn>.wsp, e.g. wt-pad-glass-choir-001.wsp
  held_back/          init-neural.wsp, not shipped: without a model its oscillator is silent
  legacy/             the WP-142 .fb init presets, kept as fixtures of the upgrade
                      formant-filter-v3.fb holds bytes written as schema version 3, formant-filter-v2.wsp
                      the same sound as format version 2: never write them anew
```

Every build writes the master index of the bank from the presets themselves
(`src/presets/index.zig`) and installs it beside them as
`share/worldsynth/presets/preset_index.json`: id, name, engine, category, path
from the bank's folder, tags and what the preset sounds like. It is not in the
repository, so it cannot fall behind the presets. `zig build check-preset-index`
holds the installed one against the installed presets: no path without a file,
no preset without an entry, no two of one id.

The program and the plugin find the factory bank in `factory/` beside
themselves (an unpacked release; a folder of that name counts only with the
`init/` of a bank in it), in `../share/worldsynth/presets/factory` of an installed
program, in `$XDG_DATA_HOME/worldsynth/factory`, in
`worldsynth/presets/factory` of `$XDG_DATA_DIRS` and in the folders of
`$WORLDSYNTH_FACTORY_PRESETS`.

User presets live in `$XDG_DATA_HOME/worldsynth/presets` (else
`~/.local/share/worldsynth/presets`). `upgrade` rewrites older files there as
the current version and keeps each original in `.v1-backup/`. One that holds a
parameter this build does not know stays as it is.

### Sound files of a preset

The wav files of a bank lie in `samples/` of its folder. A layer that plays some
names them, one entry per oscillator: `"samples": ["drums/kick.wav", null, null]`.
A name is relative, ends in `.wav`, has no `..` and leads over no link; that is
checked when a preset is loaded too, not only when it is written. A user's preset
finds its files in the user's folder first and then in the factory bank, a factory
preset only in its bank.

Those of the factory bank are not in the repository. `presets/factory/samples.lock.json` names the archive of a release
that holds them and the checksum of every file; `python3 scripts/factory_samples.py fetch` puts them in their place, and
`check` says which is missing, another one or not of the list. A build installs them beside the presets.

A save names the files that lie there. One from elsewhere stays in the `tail` with its
path: the preset plays whole on this machine only, the browser says so after the
save, and `check` fails it (`sample_path`). A file the bank does not have is
`missing_sample`: the rest of the preset plays, that oscillator is silent, the window
marks the preset's name in the top bar and names the file in the browser, `check` fails,
and saving the preset again keeps the name. A preset that the plugin's host loads from
its own browser is told the same way, and the host's log names the file. The state a host
saves in its project keeps the paths, as before.

For a preset named by its path (the tool, a host) the bank is its folder, or the one
above when that folder is a family's (`fm`, `init`).

A later version of the format can rename a parameter (`RENAMES` in
`src/presets/format.zig`, by the version it came with) or change what its
values mean (`VALUE_STEPS`: a function that turns every value of a layer,
and of each scene laid over its layer, into today's). Loading applies both,
so an older file plays as it did; `check` warns (`values_migrated`) and
`worldsynth-presets upgrade --in-place FILE.wsp` writes it anew as today's,
the original beside it as `FILE.wsp.vN` (N its version). A file holding a
parameter this build does not know is not rewritten: that would lose it.

Version 3 (WP-513, WP-444) is such a step: the voice's formant filter (filter
type 3) now takes its vowel from the morph, its place from the cutoff and its
sharpness from the resonance. A file of version 2 gets the vowel it
played (its resonance plus 0.15 of its morph) as the morph, the resonance 0,
the cutoff 1000 Hz with no key tracking or envelope, and a matrix slot onto
the resonance goes to the morph with half its amount. The plugin's saved
state is brought over by the same function (`preset_migration.zig`); it counts
its versions by itself, and there the step is from 3 to 4.

## The tool

```sh
zig build presets-tool -Doptimize=ReleaseFast --search-prefix "$HOME/worldsynth-sysroot"
T=zig-out/bin/worldsynth-presets
$T check --factory presets/factory          # every parameter, meta, loudness, peaks, DC, silence
$T check --factory --phrase full presets/factory   # eight keys at full velocity: the peak
$T lint --factory presets/factory           # the file checks alone
$T render PRESET --out take.wav --phrase roll   # one key struck eight times a second: does a strike cut the last one off?
$T render PRESET --out take.wav             # 44.1 kHz, 32-bit float stereo, no sound card
$T render PRESET --out take.wav --output-stage off --seed 3 --key 60 --tail 8
                                            # as the plugin plays by default, oscillators standing anywhere, from C4, 8 s after the last key
$T info                                     # how the tool was built: mode, CPU, commit
$T compare PRESET --ref take.wav            # same samples / same sound / different
$T new --name "Glass Choir" --category pad --tags airy,evolving --set osc1_engine=7 --out x.wsp
$T index presets/factory --out presets/preset_index.json
$T audition presets/factory --out "$TMPDIR/audition"   # index.html to listen through a bank
$T spec                                     # every parameter with its range, for generators
$T analyse --write presets/factory          # meta.character (five axes, width, mod_rate_hz, centroid_hz, flatness, rolloff_hz) on one held note C3, tags proposed
$T analyse --json A.json REFERENCES/*.wav   # the character of recordings, measured as recorded
$T measure take.wav                         # loudness and true peak of a WAV (BS.1770-4)
$T genome PRESET                            # a genetic preset's partials against its genome
```

`--output-stage off` is the plugin's way: the stage is off there unless the player switches it on (LIMITER). A preset names
it as `output_stage`, but loading one and INIT leave it as the player set it; only the project of a host brings it back.
Here, where nobody plays, the preset's own value counts. Notes begin at the start of a block of 128 samples here; a plugin splits its block at the event. The
two are equal sample for sample when the host puts its notes on multiples of 128 and runs blocks of that length.

The init presets and the gate:

```sh
python3 -I tools/presets/make_init.py --tool $T                 # the init presets anew from the build's defaults
python3 -I tools/presets/bank_gate.py gate --tool $T --bank presets/factory --ranges presets/category_ranges.json --report GATE.json
```

Every take comes from a fresh engine of the build, so a check measures what
the standalone and the plugin play, and the same preset gives the same samples
on every run. The limits (`check.Limits`): true peak at most -1 dBTP,
integrated loudness between -26 and -10 LUFS, DC at most 0.01, the take rung
out to -60 dBFS by its end (a warning). The loudness is that of the phrase a
category is played with, so that presets browsed one after another are about
equally loud. Eight keys at full velocity (`--phrase full`) may be louder than
that: up, the peak is their limit; down, it is the same. CI runs both over every
factory preset but the init presets, and `genome` over those of the genetic
engine.

## Genomes

The genetic engine (oscillator engine 15) plays a genome: 32 partial genes
(a signed sine series, -1 to 1) and five control genes (tilt, odd/even,
formant, peak, motion), the raw block `genome` of a layer (parameters 830 to
866). The genome becomes four key frames and a table built beside the audio
thread, as the user's wavetable is; a genome that changes under a note is
blended in over 10 ms, so a genetic voice costs what a wavetable voice costs.
Layers on the default genome share one table; a layer with a genome of its
own has two of 20 MB, built one after the other.
Each key frame peaks at 1.0, as the factory wavetable's frames do: the genes
shape the spectrum, not the level (32 equal partials would otherwise peak
twenty times higher than a saw and clip at the output).
The genes are saved with a preset. The window has an editor for them; its breeder
and randomizer do not vary them yet.

`$T genome PRESET` plays a held C3 with the genome of layer 1 alone (every
other parameter at its default, the filter bypassed) and sets its 32
partials against the genome's first key frame: a partial the genome holds
above -40 dB within 0.5 dB, none it holds below -60 dB louder than -60 dB.
The offline renderer builds the tables before the first block, so a take of
a genetic preset plays its genome from the first sample.

## Release by measurement

A factory preset is let through by measurement, not by ear. `bank_gate.py
gate` passes a preset when `check --factory` passes it, every test of the ears
suite `presets` gives it at least 9 (offline on the same file; with `--clap
worldsynth.clap` the tests in the plugin too, and without it the closing line
says that the plugin was not judged; a drum or an effect without a pitch is not
asked for one, and a preset fails when any other test gave no result),
its character lies within the range of its category, nothing cancels when left
and right are added, no other preset of the bank sounds the same, and no
preset of another family measures exactly alike (the fingerprint of an engine
that plays nothing of its own).

What was not measured is never a pass. An axis without a number, a slow sound
without its five seconds, a comparison of two presets that broke off, or a take
in which the engine found samples that were no number: each fails the preset,
and the line of the preset says which it was.

The range of a category (`presets/category_ranges.json`) is measured, not
chosen, and never on sounds of this synthesizer, which would only agree with
themselves. It has two sources:

- **CC0 recordings of instruments** that play this part. A bass is
  played by a double bass, a tuba, an organ pedal. Each recording is cut to the
  2.5 s a preset is held for (pads, strings, ambient and texture to 5 s as well,
  for the movement). Brightness, warmth and richness go with the pitch, so only
  notes within an octave of C3 count for them. Every instrument weighs the same,
  however many recordings it has. The range is their 10th to 90th percentile,
  widened by 0.1.
- **Computed tones** for what no instrument plays: a sine sub, an open saw,
  seven detuned saws, a noise sweep, the vowels of Peterson and Barney (1952).
  Each is added up from its formula. Where one lies outside, the range ends at it.

An axis with fewer than five recordings of three instruments has no range. The
report says so of each such preset and counts those of a category without any
range ("NO RANGE"); the other gates hold for them as ever.

A range says something only if it turns away what does not belong. Each was
tried on that before it was frozen: whole instruments are held back one after
the other, the range is measured on the rest, and the instrument is judged with
all axes at once, as a preset is. It is turned away when at least half of its
recordings are. A category counts as **shown** (`role_shown`) when

1. at most 20 % of its own instruments are turned away,
2. at least 50 % of the instruments of other categories are, and
3. more of those than in 99 of 100 trials with the instruments dealt out to the
   categories at random.

A category with no recorded instrument at all is never shown: `vocal` has only
computed vowels, and one recipe held against itself proves nothing.

Two pairs share one range, because the same instruments play both parts: `arp`
takes that of `pluck`, and `texture` and `ambient` have one together. Shown means
there that the pair is told from all other categories, not that an arp is told
from a pluck or a texture from an ambient sound.

The file holds these numbers for each category. Where one of the three fails,
the range still turns outliers away, but a preset inside it is reported as
"NOT SHOWN" to be what its category says, with the reason (`why_not_shown`),
and is never counted as in range.

Beside the five stored axes the gate holds a preset to more
measurements of the same held note (`character.zig`, in `analyse --json`
and beside the axes in `meta.character`; the radar and the search use the
five). The width is compared only between presets: in a recording it is the
room and the microphones, not the instrument.

| Measurement | What it is | Known values (tests) |
|---|---|---|
| `width` | the smaller over the larger eigenvalue of the covariance of left and right: how much of the sound is not one source; `correlation` beside it | mono, hard panned, one side inverted: 0; independent channels: 0.99; correlation 0.5: 0.33, 0.9: 0.053 |
| `centroid_hz`, `flatness`, `rolloff_hz` | the spectrum of the held sound from 20 Hz to 16 kHz in plain numbers: its centre of gravity, the geometric over the arithmetic mean of its power, and the frequency below which 85 % of the power lies | a sine of 220 Hz: rolloff at 220 Hz; a saw of 220 Hz: at its fourth partial, 880 Hz; white noise: 13.6 kHz, flatness over 0.5 |
| `mod_rate` | the rate of the periodic part of the movement (level or centroid): the sine that, fitted with a parabola by least squares, explains at least 40 % of the curve's movement, from two cycles in the note to 20 Hz; on a log scale 0.25 Hz (0) to 20 Hz (1), `mod_rate_hz` and `mod_source` (`level`, `centroid`, `none`) beside it | tremolo 0.8, 3, 7, 15 Hz and a filter wobble of 3 Hz within 3 %; a decay, a closing filter, a steady tone, a random level: none |
| `movement_hold` | the movement in the same arithmetic, but only where the sound is held: from the start of the movement's window until the sound last lies within 12 dB of its loudest before the key is let go (a silence in between counts as 30 dB down); `hold_s` beside it, null under half a second | a decay after a steady second: the movement of the whole note counts it, this one does not; a tremolo: both alike; a gate of 2 Hz moves, however deep it shuts |
| `decay` | how fast the level falls while the key is down, `decay_db_s` in dB a second: between the first and the last window of 2 ms that lie within 12 dB of the loudest before the key is let go, the line through the medians of the first and the last third; on a log scale 0 (0) to 240 dB/s (1). It counts within an octave of C3: a low string rings longer than a high one | decays of 2, 8, 30 and 120 dB/s within 3 %; a steady tone, a swell, a tremolo and a tone its player ends early: under 0.5 |
| `fundamental` | for a bass, on C2: the power from 20 Hz to 2.5 times the fundamental (so with its octave) over all power from 20 Hz, `fundamental_db`; 0 dB is 1, -30 dB is 0 | four partials alike: -3.0 dB; no fundamental: under -40 dB; the octave below alone: 0 dB |

`correlation` says what a sound loses in mono: two channels that have nothing
in common (0) lose 3 dB when they are added, and what loses more is cancelled.
A preset below 0 fails, over the whole sound or below 150 Hz alone
(`correlation_low`, null where the sound has less than a thousandth of its
power there): a bass that is gone hides behind the rest.

The gate holds the movement to `movement_hold`: over the whole note a decay
counts as movement. Plucks, bells and percussion are over before they are
held; they keep the whole note. Pads, strings, ambient and texture are also
measured on one note of five seconds (`--phrase sustain`), and the larger
movement counts. A preset that is not held for half a second fails where fewer
than a tenth of the recordings (and there are twenty or more) are not either;
elsewhere the movement does not apply to it. The rate is held only when the
preset modulates periodically; whether a sound moves at all is the movement
axis. A bass is played on C2 as well (`analyse --key 36`), where basses play and
where it has to carry its fundamental. With `--quotas FILE` the bank as a whole
fails when a family or the bank has fewer presets than the file asks;
`--partial` reports that without failing, for a bank still being made.
