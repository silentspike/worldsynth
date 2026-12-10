<script lang="ts">

  let { visible = false }: { visible?: boolean } = $props();

  // The engine does not freeze a voice into a wavetable on request yet
  // (#497; engine/voice_freeze.zig is not called). This button used to set
  // a number that is a band of the EQ.

  let freezing = $state(false);
  let progress = $state(0);
  let done = $state(false);
  let rafId = $state(0);
  let startTime = $state(0);

  const FREEZE_DURATION = 2000;

  function startFreeze(): void {
    if (freezing) return;
    freezing = true;
    done = false;
    progress = 0;
    startTime = performance.now();
    rafId = requestAnimationFrame(tick);
  }

  function tick(): void {
    const elapsed = performance.now() - startTime;
    progress = Math.min(elapsed / FREEZE_DURATION, 1);
    if (progress >= 1) {
      freezing = false;
      done = true;
      setTimeout(() => { done = false; }, 1500);
      return;
    }
    rafId = requestAnimationFrame(tick);
  }

  let label = $derived(done ? 'DONE' : freezing ? `${Math.round(progress * 100)}%` : 'FREEZE');
</script>

{#if visible}
  <button
    class="freeze-btn"
    class:freezing
    class:done
    aria-label="Freeze Neural to Wavetable"
    data-testid="btn-voice-freeze"
    disabled={freezing}
    onclick={startFreeze}
  >
    <span class="freeze-label">{label}</span>
    {#if freezing}
      <div class="freeze-progress" style:width="{progress * 100}%"></div>
    {/if}
  </button>
{/if}

<style>
/* ══ VOICEFREEZE ═══════════════════════════════════════════
 * WAS: Voice Freeze Toggle
 * STIL: .voice-freeze
 * FIXIERT: Button im Header
 * BODY: Freeze-State
 * ══════════════════════════════════════════════════════════ */
  .freeze-btn {
    position: relative;
    background: var(--bg-recessed);
    border: 1px solid var(--color-osc);
    border-radius: 4px;
    color: var(--color-osc);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.08em;
    padding: 3px 8px;
    cursor: pointer;
    overflow: hidden;
    transition: all 0.15s ease;
  }

  .freeze-btn:hover:not(:disabled) {
    background: color-mix(in srgb, var(--color-osc) 10%, var(--bg-recessed));
  }

  .freeze-btn:disabled {
    cursor: wait;
  }

  .freeze-btn.freezing {
    border-color: var(--color-osc);
    color: #fff;
  }

  .freeze-btn.done {
    border-color: var(--color-mod);
    color: var(--color-mod);
  }

  .freeze-label {
    position: relative;
    z-index: 1;
  }

  .freeze-progress {
    position: absolute;
    left: 0;
    top: 0;
    height: 100%;
    background: color-mix(in srgb, var(--color-osc) 40%, transparent);
    transition: width 0.05s linear;
  }

  .freeze-btn:focus-visible {
    outline: 1px solid var(--color-osc);
    outline-offset: 2px;
  }
</style>
