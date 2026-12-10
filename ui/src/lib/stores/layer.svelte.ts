/** Layer Store — A/B/C/D synthesis layers (WP-124, WP-499) */
import { LAYER_COUNT, LAYER_STRIDE } from '$lib/params/engine';

export { LAYER_COUNT, LAYER_STRIDE };
export const LAYER_NAMES = ['A', 'B', 'C', 'D'] as const;
export type LayerName = (typeof LAYER_NAMES)[number];

let activeLayer = $state(0);

/** On or off is the engine's parameter `layer_on` of each layer (WP-499);
 *  the store reads and sends it through these two (set by the param store,
 *  which imports this one). */
let readOn: (layer: number) => boolean = (layer) => layer === 0;
let sendOn: (layer: number, on: boolean) => void = () => {};
export function connectLayerSwitches(read: (layer: number) => boolean, send: (layer: number, on: boolean) => void): void {
  readOn = read;
  sendOn = send;
}

export const layerStore = {
  get active(): number {
    return activeLayer;
  },
  get activeName(): LayerName {
    return LAYER_NAMES[activeLayer];
  },
  get enabled(): boolean[] {
    return Array.from({ length: LAYER_COUNT }, (_, layer) => readOn(layer));
  },

  select(index: number): void {
    if (index >= 0 && index < LAYER_COUNT) activeLayer = index;
  },

  /** Switch a layer on or off. Off, it takes no new notes and lets what it
   *  plays ring out; layer A too. */
  toggleEnabled(index: number): void {
    if (index < 0 || index >= LAYER_COUNT) return;
    sendOn(index, !readOn(index));
  },

  /** Resolve a base paramId to the active layer's paramId */
  resolveParam(baseId: number): number {
    return baseId + activeLayer * LAYER_STRIDE;
  },
} as const;
