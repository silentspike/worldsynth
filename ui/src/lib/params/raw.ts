// Raw parameter ranges for UI-only transport paths that do not have enum IDs.
// From src/engine/param.zig through the generated engine.ts; they stood here
// as numbers of their own, "mirrored" by hand (#539 A20).

export {
  MOD_MATRIX_BASE as MOD_MATRIX_RAW_BASE,
  MOD_MATRIX_SLOT_STRIDE,
  LFO_STEP_BASE as LFO_STEP_RAW_BASE,
  LFO_DRAW_BASE as LFO_DRAW_RAW_BASE,
} from '$lib/params/engine';
