<script lang="ts">
  import { recorder } from '$lib/stores/recorder.svelte';
  import NumberField from './NumberField.svelte';
  import { P } from '$lib/params/engine';

  // The mod recorder records the move of the XY pad (Macro 1 and Macro 2)
  // and has the engine play it back into the two macros: once or in a loop,
  // as long as it was or fitted to the tempo, started by PLAY or by every key.
  // (This panel used to draw "the last parameter" and announce a recording
  // on a number that is a band of the EQ.)

  const W = 100;
  const H = 40;

  // The playhead moves between two words of the engine: a count of frames to draw it by.
  let frame = $state(0);
  $effect(() => {
    if (!recorder.playing && !recorder.recording) return;
    let raf = requestAnimationFrame(function tick() {
      frame += 1;
      raf = requestAnimationFrame(tick);
    });
    return () => cancelAnimationFrame(raf);
  });

  let lines = $derived.by(() => {
    if (recorder.recording) {
      void frame;
      const samples = recorder.taken;
      const span = Math.max(samples.length > 0 ? samples[samples.length - 1].t : 0, 0.1);
      return {
        x: samples.map((s) => `${(s.t / span) * W},${(1 - s.x) * H}`).join(' '),
        y: samples.map((s) => `${(s.t / span) * W},${(1 - s.y) * H}`).join(' '),
      };
    }
    if (!recorder.recorded) return { x: '', y: '' };
    const knots = recorder.knots;
    return {
      x: knots.map((k) => `${k.when * W},${(1 - k.x) * H}`).join(' '),
      y: knots.map((k) => `${k.when * W},${(1 - k.y) * H}`).join(' '),
    };
  });

  let playhead = $derived.by(() => {
    void frame;
    return recorder.phaseNow();
  });

  let length = $derived.by(() => {
    if (recorder.recording) {
      void frame;
      const samples = recorder.taken;
      return `${(samples.length > 0 ? samples[samples.length - 1].t : 0).toFixed(1)}s`;
    }
    if (!recorder.recorded) return '';
    const beats = Math.round(recorder.beats);
    if (beats >= 1) return beats === 1 ? '1 beat' : `${beats} beats`;
    return `${recorder.lengthS.toFixed(1)}s`;
  });
</script>

<div class="mod-recorder" role="group" aria-label="Mod Recorder">
  <div class="rec-controls">
    <button
      class="rec-btn"
      class:active={recorder.recording}
      aria-label={recorder.recording ? 'Stop recording' : 'Record the XY pad'}
      aria-pressed={recorder.recording}
      title="Record the move of the XY pad (Macro 1 and Macro 2), up to 10 s"
      data-testid="btn-mod-rec"
      onclick={() => recorder.toggleRecord()}
    >REC</button>
    <button
      class="tog-btn"
      class:active={recorder.playing}
      disabled={!recorder.recorded || recorder.recording}
      aria-label="Play the gesture"
      aria-pressed={recorder.playing}
      title="Play the gesture into Macro 1 and Macro 2"
      data-testid="btn-mod-play"
      data-param-id={P.rec_play} data-value={1} data-off={0}
      onclick={() => recorder.togglePlay()}
    >PLAY</button>
    {#if recorder.recorded && !recorder.recording}
      <button
        class="clear-btn"
        aria-label="Clear recording"
        data-testid="btn-mod-clear"
        data-param-id="{P.rec_play} {P.rec_length} {P.rec_beats}" data-value="0 0 0"
        onclick={() => recorder.clear()}
      >CLR</button>
    {/if}
    <span class="rec-duration" data-testid="text-mod-length">{length}</span>
  </div>
  <div class="rec-controls">
    <button
      class="tog-btn"
      class:active={recorder.loop}
      aria-label="Loop"
      aria-pressed={recorder.loop}
      title={recorder.loop ? 'Loop: the gesture goes round' : 'Once: the gesture plays and holds its end'}
      data-testid="btn-mod-loop"
      data-param-id={P.rec_loop} data-value={1} data-off={0}
      onclick={() => recorder.toggleLoop()}
    >LOOP</button>
    <button
      class="tog-btn"
      class:active={recorder.sync}
      aria-label="Fit to the tempo"
      aria-pressed={recorder.sync}
      title={recorder.sync ? 'With the tempo: the gesture lasts whole beats' : 'Free: the gesture lasts as long as it was played'}
      data-testid="btn-mod-sync"
      data-param-id={P.rec_beats} data-value="on" data-off={0}
      onclick={() => recorder.toggleSync()}
    >SYNC</button>
    <NumberField
      paramId={P.rec_beats} label="Beats of the gesture" testid="field-mod-beats" min={0} max={600} value={0}
      format={(n) => (n === 0 ? 'free' : `${n} bt`)} parse={(text) => (/^free$/i.test(text) ? 0 : parseInt(text, 10))}
      title="How many beats the gesture lasts; free: as long as it was played. SYNC takes the nearest whole number. A new recording sets it anew. Drag, wheel, arrow keys, or double-click to type"
    />
    <button
      class="tog-btn"
      class:active={recorder.keyStart}
      aria-label="Start with every key"
      aria-pressed={recorder.keyStart}
      title={recorder.keyStart ? 'Every key starts the gesture again' : 'The gesture runs on, whatever is played'}
      data-testid="btn-mod-key"
      data-param-id={P.rec_trigger} data-value={1} data-off={0}
      onclick={() => recorder.toggleKeyStart()}
    >KEY</button>
  </div>

  <!-- The gesture: Macro 1 (X) and Macro 2 (Y) over its length -->
  <div class="gesture">
  <svg class="waveform" viewBox="0 0 {W} {H}" preserveAspectRatio="none" aria-label="Recorded gesture" data-testid="canvas-mod-gesture">
    {#if lines.y}
      <polyline points={lines.y} fill="none" stroke="var(--color-osc)" stroke-opacity="0.7" stroke-width="1" vector-effect="non-scaling-stroke" />
    {/if}
    {#if lines.x}
      <polyline points={lines.x} fill="none" stroke="var(--color-mod)" stroke-width="1.5" vector-effect="non-scaling-stroke" />
    {/if}
    {#if playhead >= 0}
      <line x1={playhead * W} y1="0" x2={playhead * W} y2={H} stroke="var(--text-primary)" stroke-opacity="0.8" stroke-width="1" vector-effect="non-scaling-stroke" />
    {/if}
    {#if recorder.recording}
      <rect x="0" y="0" width={W} height={H} fill="rgba(255,0,0,0.06)" />
    {/if}
  </svg>
  <!-- What the empty field is for: without it, it was a black box. -->
  {#if !recorder.recorded && !recorder.recording}
    <span class="gesture-hint">REC, then move the XY pad</span>
  {/if}
  </div>
</div>

<style>
/* ══ MODRECORDER ═══════════════════════════════════════════
 * WAS: Modulations-Recorder (Aufnahme + Wiedergabe der XY-Geste)
 * STIL: .mod-recorder, .rec-controls
 * FIXIERT: Box 178x103px
 * BODY: Aufnahme, Wiedergabe, Geste mit Abspielzeiger
 * ══════════════════════════════════════════════════════════ */
  .mod-recorder {
    background: var(--bg-panel);
    border: var(--panel-border);
    border-radius: var(--panel-radius);
    box-shadow: var(--panel-shadow);
    display: flex;
    flex-direction: column;
    padding: 0.375rem 0.5rem;
    gap: 3px;
    overflow: hidden;
  }

  .rec-controls {
    display: flex;
    align-items: center;
    gap: 4px;
  }

  .rec-btn,
  .tog-btn,
  .clear-btn {
    background: var(--bg-recessed);
    border-radius: 4px;
    cursor: pointer;
    padding: 2px 5px;
    height: 18px;
    transition: all 0.15s ease;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    color: var(--text-dim);
    display: flex;
    align-items: center;
    justify-content: center;
  }

  .rec-btn {
    border: 1px solid #cc3333;
  }

  .rec-btn:hover,
  .tog-btn:hover:not(:disabled) {
    color: var(--text-primary);
  }

  .rec-btn.active {
    background: #cc3333;
    color: #fff;
    box-shadow: 0 0 8px rgba(204, 51, 51, 0.6);
    animation: pulse 1s ease-in-out infinite;
  }

  @keyframes pulse {
    0%, 100% { box-shadow: 0 0 4px rgba(204, 51, 51, 0.4); }
    50% { box-shadow: 0 0 12px rgba(204, 51, 51, 0.8); }
  }

  .tog-btn {
    border: 1px solid var(--color-osc);
  }

  .tog-btn.active {
    color: #fff;
    background: var(--color-osc);
    border-color: var(--color-osc);
    box-shadow: 0 0 8px color-mix(in srgb, var(--color-osc) 40%, transparent);
  }

  .tog-btn:disabled {
    opacity: 0.35;
    cursor: default;
  }

  .clear-btn {
    border: 1px solid var(--border-subtle);
    padding: 2px 4px;
  }

  .clear-btn:hover {
    color: #ff4444;
    border-color: #ff4444;
  }

  .rec-btn:focus-visible,
  .tog-btn:focus-visible,
  .clear-btn:focus-visible {
    outline: 1px solid var(--color-mod);
    outline-offset: 2px;
  }

  .gesture {
    position: relative;
    flex: 1;
    min-height: 0;
    display: flex;
  }

  .gesture-hint {
    position: absolute;
    inset: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    text-align: center;
    padding: 0 0.5rem;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    pointer-events: none;
  }

  .waveform {
    flex: 1;
    min-height: 0;
    width: 100%;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    box-shadow: inset 0 1px 3px rgba(0, 0, 0, 0.3);
  }

  .rec-duration {
    margin-left: auto;
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    color: var(--text-dim);
    white-space: nowrap;
  }
</style>
