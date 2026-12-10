<script lang="ts">
  /**
   * Screenshot Overlay — Shutter-slide animation for Claude-API screenshots.
   * WP-123
   */
  let { active = false }: { active?: boolean } = $props();
</script>

{#if active}
  <div class="screenshot-overlay" aria-hidden="true">
    <div class="shutter"></div>
  </div>
{/if}

<style>
/* ══ SCREENSHOTOVERLAY ═════════════════════════════════════
 * WAS: Internes Screenshot-Overlay (deprecated)
 * STIL: .screenshot-overlay
 * FIXIERT: Fullscreen Overlay
 * BODY: Screenshot-Status
 * ══════════════════════════════════════════════════════════ */
  .screenshot-overlay {
    position: fixed;
    inset: 0;
    z-index: 9999;
    pointer-events: none;
    overflow: hidden;
  }

  .shutter {
    position: absolute;
    top: 0;
    left: 0;
    width: 100%;
    height: 100%;
    background: rgba(255, 255, 255, 0.15);
    animation: shutter-slide 400ms ease-out forwards;
  }

  @keyframes shutter-slide {
    0% {
      transform: translateY(-100%);
      opacity: 0.8;
    }
    50% {
      opacity: 0.3;
    }
    100% {
      transform: translateY(100%);
      opacity: 0;
    }
  }
</style>
