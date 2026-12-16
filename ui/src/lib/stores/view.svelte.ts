/** One sound of the breeder. */
export interface Child {
  id: number;
  selected: boolean;
  playing: boolean;
  /** Values by the number of the parameter in a layer. */
  params: Record<number, number>;
}

/**
 * What the window shows of the synth: the open tab, the chosen point, band or
 * route. None of it is a parameter, and the engine knows nothing of it.
 *
 * The sections are made anew when the engine tells its whole state (after
 * connecting, INIT, a reset) and when another layer is shown. Kept in the
 * sections, these choices went back to the first tab each time: whoever had
 * MSEG 2 open then worked on MSEG 1 without noticing.
 *
 * A choice that is not there any more (a point of a shape that has fewer now)
 * falls back to the last one there is; the section that shows it sees to that.
 */
export const view = $state({
  /** Which envelope the envelope section shows. */
  envelope: 'amp' as 'amp' | 'flt' | 'mod',
  /** Filter 1 or 2. */
  filter: 1,
  /** The MSEG shown (0 to 3) and its chosen point. */
  mseg: 0,
  msegPoint: 1,
  /** The chosen step of the sequencer. */
  seqStep: 0,
  /** The slot of the matrix whose amount is open, or none. */
  route: null as number | null,
  /** The band of the EQ the number fields belong to. */
  eqBand: 0,
  /** The key frame of the drawn wavetable. */
  wavetableKey: 0,
  /** How the breeder breeds. */
  breedMode: 'quick' as 'quick' | 'deep',
  mutation: 0.3,
  /** The eight sounds bred last, and how often they were bred. */
  children: Array.from({ length: 8 }, (_, id): Child => ({ id, selected: false, playing: false, params: {} })),
  generation: 0,
  seeded: false,
});
