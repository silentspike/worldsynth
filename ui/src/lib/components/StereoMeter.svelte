<script lang="ts">
  import { meteringStore } from '$lib/stores/params.svelte';

  // The stereo image of the output, as the engine measured it
  // (stereo_meter.zig): how alike the channels are and how wide. A
  // correlation below 0 loses itself in mono; the width is the side
  // against the mid in dB (-60: mono).
  let stereo = $derived(meteringStore.stereo);
  // Two decimals, the sign after rounding: what is written decides the colour (no red "-0.00").
  let corr = $derived(stereo?.correlation == null ? null : Math.round(stereo.correlation * 100) / 100 || 0);
  let width = $derived(stereo?.widthDb ?? null);
  let measured = $derived(stereo !== undefined);

  let grade = $derived(corr === null ? 'none' : corr < 0 ? 'bad' : corr < 0.3 ? 'wide' : 'good');
  let color = $derived(grade === 'bad' ? '#ff4444' : grade === 'wide' ? '#ffaa00' : '#44cc44');
  // The bar from the centre: right for alike, left for opposite.
  let left = $derived(corr === null ? 50 : Math.min(50, 50 + corr * 50));
  let span = $derived(corr === null ? 0 : Math.abs(corr) * 50);
  // Whole dB, the sign after rounding (no "+0" or "-0").
  let widthDb = $derived(width === null ? null : Math.round(width) || 0);
  let widthText = $derived(width === null || widthDb === null ? '–' : width <= -60 ? 'mono' : `${widthDb > 0 ? '+' : ''}${widthDb}`);
  let text = $derived(corr === null ? '–' : `${corr >= 0 ? '+' : ''}${corr.toFixed(2)}`);
  let title = $derived(!measured
    ? 'Stereo image: the engine does not measure it'
    : corr === null
      ? 'Stereo image: silence'
      : `Correlation ${text} (1: mono, 0: unrelated, below 0: lost in mono); width ${width === null ? '–' : width <= -60 ? 'mono' : `${width.toFixed(1)} dB side against mid`}`);
</script>

<div class="stereo-meter" class:silent={corr === null} title={title} data-testid="meter-stereo">
  <span class="st-label">ST</span>
  <div
    class="st-bar"
    role="meter"
    aria-label="Stereo correlation {text}"
    aria-valuemin={-1}
    aria-valuemax={1}
    aria-valuenow={corr ?? 0}
  >
    <div class="st-centre"></div>
    <div class="st-fill" style:transform="translateX({left}%) scaleX({span / 100})" style:background={color}></div>
  </div>
  <span class="st-value" data-testid="label-stereo-correlation" data-test-text>{text}</span>
  <span class="st-width" data-testid="label-stereo-width" data-test-text>W {widthText}</span>
</div>

<style>
/* ══ STEREOMETER ═══════════════════════════════════════════
 * WHAT: the stereo image of the output: correlation and width
 * STYLE: .stereo-meter, as .cpu-monitor
 * FIXED: height 13px; the bar takes the width that is left
 * BODY: correlation -1 to +1, width in dB (W)
 * ══════════════════════════════════════════════════════════ */
  .stereo-meter {
    display: flex;
    align-items: center;
    gap: 4px;
    flex: 1 1 0;
    min-width: 0;
    white-space: nowrap;
  }

  .st-label,
  .st-value {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
  }

  .st-label {
    color: var(--text-dim);
    letter-spacing: 0.08em;
  }

  .st-value {
    color: var(--text-secondary);
    min-width: 30px;
    text-align: right;
  }

  .st-bar {
    position: relative;
    flex: 1 1 0;
    min-width: 10px;
    height: 8px;
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 2px;
    overflow: hidden;
  }

  .st-centre {
    position: absolute;
    left: 50%;
    top: 0;
    bottom: 0;
    width: 1px;
    background: var(--border-subtle);
  }

  .st-fill {
    position: absolute;
    inset: 0;
    transform-origin: left;
    transition: transform 0.15s ease, background 0.3s ease;
  }

  .st-width {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 600;
    color: var(--text-dim);
    min-width: 36px;
  }

  .stereo-meter.silent .st-value {
    color: var(--text-dim);
  }
</style>
