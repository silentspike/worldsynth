import { untrack } from 'svelte';

/**
 * Keeps state a control holds of its own (a select's choice, a toggle, a
 * pill) in step with the engine.
 *
 * Selects and toggles copied their value from the parameter store when they
 * were made and only wrote it afterwards. They were made anew on a whole
 * state (connect, reset, INIT, a layer switch), but a single value set by
 * someone else did not reach them: another client, a suite, MIDI, the scene
 * morph (`param_values` without `full`, #537). The knobs followed, the
 * selects beside them showed the old choice while the engine played the new
 * one (29 controls, test_ui_engine_state.py, #539).
 *
 * `read` reads the parameter store; it runs again whenever a value it read
 * changes, and `write` gets what it returns when that differs from the last
 * reading. A change made at the control itself goes to the store first
 * (`paramStore.send`), so the reading that follows equals the control's own
 * state and nothing is undone.
 *
 * Call it while the component is being set up, like `$effect`.
 */
export function follow<T>(read: () => T, write: (value: T) => void): void {
  let last: string | undefined;
  $effect(() => {
    const value = read();
    const key = JSON.stringify(value);
    if (key === last) return;
    last = key;
    untrack(() => write(value));
  });
}
