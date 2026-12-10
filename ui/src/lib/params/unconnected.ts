// Controls the UI shows for parameters the engine does not have. Each is
// named here, with its issue, so that it cannot be mistaken for a parameter
// of the engine (ui/src/lib/params/engine.ts) and cannot be forgotten.

/** The vocoder of the FX chain: the engine has no vocoder (#451). The numbers are free in the engine. */
export const UNCONNECTED = {
  vocoder_bands: 78,
  vocoder_mix: 79,
} as const;
