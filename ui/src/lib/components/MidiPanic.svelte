<script lang="ts">
  import { bridge } from '$lib/bridge';

  let flashing = $state(false);

  function panic(): void {
    bridge.midiPanic();
    flashing = true;
    setTimeout(() => { flashing = false; }, 300);
  }
</script>

<button
  class="midi-panic"
  class:flash={flashing}
  onclick={panic}
  title="MIDI Panic — alle Noten stoppen"
  aria-label="MIDI Panic"
  data-testid="btn-midi-panic"
>
  RESET
</button>

<style>
/* ══ MIDIPANIC ═════════════════════════════════════════════
 * WAS: MIDI Panic Button (All Notes Off)
 * STIL: .midi-panic
 * FIXIERT: Button 51x19px
 * BODY: Klick-Action
 * ══════════════════════════════════════════════════════════ */
  .midi-panic {
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    padding: 2px 8px;
    border: 1px solid rgba(255, 60, 60, 0.3);
    border-radius: 3px;
    background: rgba(255, 60, 60, 0.08);
    color: #ff4444;
    cursor: pointer;
    transition: all 0.15s;
    flex: 0 0 auto !important;
    height: auto !important;
  }

  .midi-panic:hover {
    background: rgba(255, 60, 60, 0.2);
    border-color: rgba(255, 60, 60, 0.5);
  }

  .midi-panic.flash {
    background: rgba(255, 60, 60, 0.5);
    color: #fff;
  }
</style>
