<script lang="ts">
  import { P, LAYER_STRIDE } from '$lib/params/engine';
  import { paramStore, meteringStore } from '$lib/stores/params.svelte';
  import { aliasRisk, highestNote, oscillatorStages, DIST_SHAPERS, type AliasMap, type AliasRisk } from '$lib/utils/aliasRisk';
  import measured from '$lib/data/alias-map.json';

  // The alias risk of the output, shown in the spectrum: what folds back of what
  // plays, at the highest note that sounds, looked up in what the engine was
  // measured to do (audio_ears/suites/alias_map.py), never guessed. A tier
  // changes two stages (src/dsp/quality.zig): the wave warps of the
  // oscillators and the distortion effect. What was not measured (FM, the
  // filter's drive, hard sync, ring and cross modulation, warps on other
  // engines) is named so, not given a number.

  const MAP = measured as unknown as AliasMap;
  const TIER_NAMES = ['eco', 'high', 'ultra'];
  const LAYERS = ['A', 'B', 'C', 'D'];
  const OSCS = [
    { n: 1, engine: P.osc1_engine, level: P.osc1_level, octave: P.osc1_octave, detune: P.osc1_detune, warps: [[P.osc1_warp1_mode, P.osc1_warp1_amount], [P.osc1_warp2_mode, P.osc1_warp2_amount]] },
    { n: 2, engine: P.osc2_engine, level: P.osc2_level, octave: P.osc2_octave, detune: P.osc2_detune, warps: [[P.osc2_warp1_mode, P.osc2_warp1_amount], [P.osc2_warp2_mode, P.osc2_warp2_amount]],
      sync: P.osc2_sync, ring: P.osc2_ring, xmodMode: P.osc2_xmod_mode, xmodAmount: P.osc2_xmod_amount },
    { n: 3, engine: P.osc3_engine, level: P.osc3_level, octave: P.osc3_octave, detune: P.osc3_detune, warps: [[P.osc3_warp1_mode, P.osc3_warp1_amount], [P.osc3_warp2_mode, P.osc3_warp2_amount]],
      sync: P.osc3_sync, ring: P.osc3_ring, xmodMode: P.osc3_xmod_mode, xmodAmount: P.osc3_xmod_amount },
  ] as const;

  function value(layer: number, id: number, fallback = 0): number {
    return paramStore.storedIn(layer, id, fallback);
  }

  let top = $derived(highestNote(meteringStore.activeNotes));

  // Each layer at its own tier (quality_tier is a layer's parameter); the worst layer stands.
  let risk = $derived.by((): AliasRisk & { tier: string } => {
    let worst: (AliasRisk & { tier: string }) | null = null;
    const unmeasuredAll: string[] = [];
    for (let l = 0; l < LAYERS.length; l++) {
      if (value(l, P.layer_on, l === 0 ? 1 : 0) < 0.5 || value(l, P.layer_level, 1) <= 0) continue;
      const name = LAYERS[l];
      const tier = TIER_NAMES[Math.round(value(l, P.quality_tier))] ?? 'eco';
      const { stages, unmeasured: open, shift } = oscillatorStages(name, OSCS.map((osc) => ({
        n: osc.n,
        engine: Math.round(value(l, osc.engine)),
        level: value(l, osc.level, osc.n === 1 ? 1 : 0),
        octave: Math.round(value(l, osc.octave)),
        detune: value(l, osc.detune),
        warps: osc.warps.map(([mode, amount]) => [value(l, mode), value(l, amount)] as [number, number]),
        sync: 'sync' in osc && value(l, osc.sync) > 0.5,
        ring: 'ring' in osc && value(l, osc.ring) > 0.5,
        xmodMode: 'xmodMode' in osc ? Math.round(value(l, osc.xmodMode)) : 0,
        xmodAmount: 'xmodAmount' in osc ? value(l, osc.xmodAmount) : 0,
      })));
      const unmeasured = new Set(open);
      if (value(l, P.fx_distortion_mix) > 0) {
        const shaper = DIST_SHAPERS[Math.round(value(l, P.fx_distortion_mode))];
        const drive = value(l, P.fx_distortion_drive, 0.5);
        if (shaper) stages.push({ stage: `dist_${shaper}`, amount: drive, label: `${name} distortion ${shaper}`, shift });
        else unmeasured.add(`${name} distortion (this shaper)`);
      }
      if (value(l, P.filter_drive) > 0) unmeasured.add(`${name} filter drive`);
      unmeasuredAll.push(...unmeasured);
      const got = aliasRisk(MAP, stages, tier, top);
      if (worst === null || (got.db !== null && (worst.db === null || got.db > worst.db))) worst = { ...got, tier };
      if (got.unmeasured.length) unmeasuredAll.push(...got.unmeasured);
    }
    const base = worst ?? { db: null, grade: 'none' as const, worst: null, unmeasured: [], tier: 'eco' };
    return { ...base, unmeasured: unmeasuredAll };
  });
  let color = $derived(risk.grade === 'harsh' ? '#ff4444' : risk.grade === 'audible' ? '#ffaa00' : risk.grade === 'clean' ? '#44cc44' : 'var(--text-dim)');
  let text = $derived(risk.db === null ? '–' : `${Math.round(risk.db)}`);
  let title = $derived(top === null
    ? 'Alias risk: no note sounds'
    : `Alias risk at key ${top}, tier ${risk.tier}: ${risk.db === null ? 'not measured' : `${risk.db.toFixed(1)} dB folds back under the harmonics (worst: ${risk.worst})`}`
      + (risk.unmeasured.length ? `; not measured: ${risk.unmeasured.join(', ')}` : '')
      + ' — 60 dB down is not heard, 40 dB down is (measured by the alias_map suite)');
</script>

<div class="alias-meter" title={title} data-testid="meter-alias">
  <span class="al-label">AL</span>
  <span class="al-dot" style:background={color}></span>
  <span class="al-value" data-testid="label-alias-db" data-test-text>{text}</span>
  {#if risk.unmeasured.length}
    <span class="al-unmeasured" data-testid="label-alias-unmeasured" data-test-text>+?</span>
  {/if}
</div>

<style>
/* ══ ALIASMETER ════════════════════════════════════════════
 * WHAT: the alias risk , in the panel of the spectrum
 * STYLE: .alias-meter, placed by .alias-place of the spectrum
 * FIXED: height 13px
 * BODY: dB under the harmonics of the highest note, a traffic light
 * ══════════════════════════════════════════════════════════ */
  .alias-meter {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .al-label,
  .al-value,
  .al-unmeasured {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
  }

  .al-label {
    color: var(--text-dim);
    letter-spacing: 0.08em;
  }

  .al-dot {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    border: 1px solid var(--border-subtle);
  }

  .al-value {
    color: var(--text-secondary);
    min-width: 22px;
    text-align: right;
  }

  .al-unmeasured {
    color: var(--text-dim);
  }
</style>
