/** What of a drawing the pointer needs (an SVGSVGElement). */
export interface Drawing {
  getScreenCTM(): { a: number; d: number; e: number; f: number } | null;
}

/**
 * Where the pointer is in a drawing, in the drawing's own units.
 *
 * Through the matrix of the drawing: it keeps its proportions inside its field
 * (preserveAspectRatio) and the field may have a border, so a share of the
 * field's width is not a share of the drawing's. Counted that way a handle did
 * not stay under the pointer that dragged it.
 */
export function pointIn(drawing: Drawing | undefined, e: { clientX: number; clientY: number }): { x: number; y: number } {
  const matrix = drawing?.getScreenCTM();
  if (!matrix) return { x: 0, y: 0 };
  return { x: (e.clientX - matrix.e) / matrix.a, y: (e.clientY - matrix.f) / matrix.d };
}
