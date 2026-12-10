// WP-193: Scene-State Store. Wird vom Scene-Worker (Engine) via
// scene_state-Event aktualisiert. UI liest saved[]/dominant/allSaved
// für SceneManager-LEDs und MorphSpace Enable-Gate.

import { layerStore, LAYER_COUNT } from './layer.svelte';

type LayerScenes = {
  saved: [boolean, boolean, boolean, boolean];
  dominant: 0 | 1 | 2 | 3;
  allSaved: boolean;
};

// The scenes of each layer (WP-499): the engine keeps them for each layer,
// and the UI shows those of the layer it shows.
const layers = $state<LayerScenes[]>(
  Array.from({ length: LAYER_COUNT }, () => ({ saved: [false, false, false, false], dominant: 0, allSaved: false })),
);
const state = {
  get saved() {
    return layers[layerStore.active].saved;
  },
  get dominant() {
    return layers[layerStore.active].dominant;
  },
  get allSaved() {
    return layers[layerStore.active].allSaved;
  },
};

export const sceneStateStore = {
  get saved() {
    return state.saved;
  },
  get dominant() {
    return state.dominant;
  },
  get allSaved() {
    return state.allSaved;
  },
  /** WP-193: Engine → UI Readback. Wird von bridge.ts beim Empfang eines
   *  scene_state-Events aufgerufen. KEINE Round-Trip-Semantik (wie paramStore.receive). */
  receive(payload: { layer?: number; saved: boolean[]; dominant: number; all_saved: boolean }): void {
    const layer = Math.max(0, Math.min(LAYER_COUNT - 1, (payload.layer ?? 0) | 0));
    const scenes = layers[layer];
    scenes.saved = [
      Boolean(payload.saved[0]),
      Boolean(payload.saved[1]),
      Boolean(payload.saved[2]),
      Boolean(payload.saved[3]),
    ];
    const d = Math.max(0, Math.min(3, payload.dominant | 0)) as 0 | 1 | 2 | 3;
    scenes.dominant = d;
    scenes.allSaved = Boolean(payload.all_saved);
  },
};
