/**
 * The names of the eight macros. They lived in the MACROS popover and went
 * with it when it closed (#539); here they stay while the UI runs.
 */
export const macroNames = $state(Array.from({ length: 8 }, (_, i) => `Macro ${i + 1}`));
