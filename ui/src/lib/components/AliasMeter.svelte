<script lang="ts">
  import { P, LAYER_STRIDE } from '$lib/params/engine';
  import { paramStore, meteringStore } from '$lib/stores/params.svelte';
  import { aliasRisk, highestNote, DIST_SHAPERS, WAVE_WARPS, type AliasMap, type AliasRisk, type Stage } from '$lib/utils/aliasRisk';
  import measured from '$lib/data/alias-map.json';

  // The alias risk of the quality meter: what folds back of what
  // plays, at the highest note that sounds, looked up in what the engine was
  // measured to do (audio_ears/suites/alias_map.py), never guessed. A tier
  // changes two stages (src/dsp/quality.zig): the wave warps of oscillator 1
  // and the distortion effect. FM and the filter's drive run at 1x in every
  // tier and are not measured: they are named so, not given a number.

  const MAP = measured as unknown as AliasMap;
  const TIER_NAMES = ['eco', 'high', 'ultra'];
  const LAYERS = ['A', 'B', 'C', 'D'];
  // The wave warps of each oscillator run on the edge path, at the rate of
  // the tier (engine.zig, warp_edges.factor_of), for the basic waveforms:
  // sine, saw, triangle, square, pulse (0 to 3 and 5; not noise). That path
  // is what the map measured (a saw). Wavetable and Phase Distortion take
  // other paths: their warps are named as not measured.
  const EDGE_WAVES = new Set([0, 1, 2, 3, 5]);
  const OTHER_PATH: Record<number, string> = { 7: 'wavetable', 11: 'phase distortion' };
  const OSCS = [
    { n: 1, engine: P.osc1_engine, level: P.osc1_level, warps: [[P.osc1_warp1_mode, P.osc1_warp1_amount], [P.osc1_warp2_mode, P.osc1_warp2_amount]] },
    { n: 2, engine: P.osc2_engine, level: P.osc2_level, warps: [[P.osc2_warp1_mode, P.osc2_warp1_amount], [P.osc2_warp2_mode, P.osc2_warp2_amount]] },
    { n: 3, engine: P.osc3_engine, level: P.osc3_level, warps: [[P.osc3_warp1_mode, P.osc3_warp1_amount], [P.osc3_warp2_mode, P.osc3_warp2_amount]] },
  ] as const;
  const FM_ENGINE = 6;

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
      const stages: Stage[] = [];
      let basic = false;
      const unmeasured = new Set<string>();
      for (const osc of OSCS) {
        if (value(l, osc.level, osc.n === 1 ? 1 : 0) <= 0) continue;
        const engine = Math.round(value(l, osc.engine));
        if (EDGE_WAVES.has(engine)) basic = true;
        for (const [mode, amount] of osc.warps) {
          const warp = WAVE_WARPS[Math.round(value(l, mode))];
          const a = value(l, amount);
          if (!warp || a <= 0) continue;
          if (EDGE_WAVES.has(engine)) stages.push({ stage: `warp_${warp}`, amount: a, label: `${name} osc ${osc.n} warp ${warp}` });
          else if (OTHER_PATH[engine]) unmeasured.add(`${name} osc ${osc.n} warp ${warp} on ${OTHER_PATH[engine]}`);
        }
      }
      if (value(l, P.fx_distortion_mix) > 0) {
        const shaper = DIST_SHAPERS[Math.round(value(l, P.fx_distortion_mode))];
        const drive = value(l, P.fx_distortion_drive, 0.5);
        if (shaper) stages.push({ stage: `dist_${shaper}`, amount: drive, label: `${name} distortion ${shaper}` });
        else unmeasured.add(`${name} distortion (this shaper)`);
      }
      for (const [engine, level] of [[P.osc1_engine, P.osc1_level], [P.osc2_engine, P.osc2_level], [P.osc3_engine, P.osc3_level]]) {
        if (Math.round(value(l, engine)) === FM_ENGINE && value(l, level, engine === P.osc1_engine ? 1 : 0) > 0) unmeasured.add(`${name} FM`);
      }
      if (value(l, P.filter_drive) > 0) unmeasured.add(`${name} filter drive`);
      unmeasuredAll.push(...unmeasured);
      const got = aliasRisk(MAP, stages, tier, top, [], basic);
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
    : `Alias risk at note ${top}, tier ${risk.tier}: ${risk.db === null ? 'not measured' : `${risk.db.toFixed(1)} dB folds back under the harmonics (worst: ${risk.worst})`}`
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
 * WHAT: the alias risk of the quality display
 * STYLE: .alias-meter, as .cpu-monitor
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
