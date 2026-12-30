<script lang="ts">
  import { meteringStore, paramStore } from '$lib/stores/params.svelte';
  import { P } from '$lib/params/engine';

  // The engine's output stage: a soft knee above -0.9 dBFS and a limiter at
  // -0.13 dBFS, with nothing changed below. In a plugin it is the player's
  // choice, as a host's mix bus has room above full scale. The standalone
  // always has it, as a guard of the converter: the button shows that and
  // cannot be pressed. What takes its block size from a host is a plugin;
  // the first metering frame says so, and until then nothing is claimed.

  let known = $derived(meteringStore.runtime !== undefined);
  let inPlugin = $derived(known && meteringStore.bufferFromHost);
  let on = $derived(inPlugin ? paramStore.stored(P.output_stage, 0) >= 0.5 : known);
  let title = $derived(
    !known ? 'Waits for the engine.'
    : inPlugin ? 'On: nothing louder than full scale leaves the main output. Peaks above -0.9 dBFS are rounded and limited, anything quieter stays as it is. A layer with an output of its own is not limited. The sound comes 32 samples later, and the host is told: it may restart the plugin for that. Off: the sound goes to the host as it is, also above full scale.'
    : 'Always on here: nothing louder than full scale reaches the sound card. Peaks above -0.9 dBFS are rounded and limited, anything quieter stays as it is. In a plugin it can be switched.',
  );
</script>

<button
  class="limit"
  class:active={on}
  class:fixed={!inPlugin}
  data-testid="btn-output-limit"
  data-param-id={inPlugin ? P.output_stage : undefined} data-value={1} data-off={0}
  aria-label="Limit the output"
  aria-pressed={on}
  disabled={!inPlugin}
  {title}
  onclick={() => paramStore.send(P.output_stage, on ? 0 : 1)}
>LIMITER</button>

<style>
  .limit {
    background: var(--bg-recessed);
    border: 1px solid var(--border-subtle);
    border-radius: 3px;
    color: var(--text-dim);
    font-family: 'JetBrains Mono', monospace;
    font-size: 0.625rem;
    font-weight: 700;
    letter-spacing: 0.05em;
    padding: 2px 5px;
    cursor: pointer;
  }

  .limit:hover {
    color: var(--text-secondary);
  }

  .limit.active {
    background: color-mix(in srgb, var(--color-master) 15%, var(--bg-recessed));
    color: var(--color-master);
    border-color: color-mix(in srgb, var(--color-master) 30%, transparent);
  }

  .limit.fixed {
    cursor: default;
  }

  .limit:focus-visible {
    outline: 2px solid var(--color-master);
    outline-offset: 1px;
  }
</style>
