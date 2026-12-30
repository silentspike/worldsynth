// The switches of the effect cards. An effect has no switch in the engine: it
// is on while its mix is away from zero (the stereo width goes both ways).
import { bridge } from '$lib/bridge';
import { LAYER_STRIDE, P } from '$lib/params/engine';
import { inLayer, paramStore } from './params.svelte';
import { isOn, lastOn, onSwitchedOff, switchedOff } from './lastOn';

/** The parameter that carries the amount of each effect. */
export const FX_MIX_PARAM: Record<string, number> = { Reverb: 61, Delay: 65, Chorus: 68, Distortion: 72, Stereo: 74, Phaser: 153, Formant: 81, Vocoder: P.fx_vocoder_mix };
/** Amount an effect comes on with when none is known of it. */
export const FX_MIX_DEFAULT: Record<string, number> = { Reverb: 0.3, Delay: 0.25, Chorus: 0.5, Distortion: 0.5, Stereo: 0.5, Phaser: 1, Formant: 0.7, Vocoder: 1 };

// The engine keeps what an effect stood at for every window (last_mix.zig).
const MIXES = new Set(Object.values(FX_MIX_PARAM));
onSwitchedOff((id, val) => {
  if (MIXES.has(id % LAYER_STRIDE)) bridge.sendCommand({ cmd: 'last_mix', id, val });
});

/** Whether an effect of the layer shown is on. */
export function effectOn(type: string): boolean {
  return isOn(paramStore.stored(FX_MIX_PARAM[type], 0));
}

/** Switches an effect of the layer shown off, or on with the mix it had there. */
export function switchEffect(type: string): void {
  const id = FX_MIX_PARAM[type];
  const mix = paramStore.stored(id, 0);
  if (isOn(mix)) {
    switchedOff(inLayer(id), mix);
    paramStore.send(id, 0);
  } else {
    paramStore.send(id, lastOn(inLayer(id)) ?? FX_MIX_DEFAULT[type]);
  }
}
