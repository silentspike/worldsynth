/**
 * Where the FM matrix draws its three operators and nine routes, in the pixels of its card.
 *
 * It was one drawing of 420 by 84, made smaller as a whole: beside two other cards its letters were 5 px high and its
 * points 4 px wide. Now only the distances shrink. A letter stays at 10 px, and the points stay as far apart as a
 * handle is wide.
 */
export const HANDLE = 20; // px, what a hand takes a point by
export const GROWS = 0.6; // a point is this much larger at its full index
const WHOLE = { width: 420, height: 84 }; // where everything has its full size

export interface FmStage {
  x: number[]; // the middle of each operator
  y: number;
  boxWidth: number;
  boxHeight: number;
  font: number;
  radius: number; // of a point at index 0
  feedback: number; // from an operator's middle to the point of its own feedback
  near: number; // from the row to the point of a route between neighbours
  far: number; // and of one across the row
}

export function fmStage(width: number, height: number): FmStage {
  const scale = Math.min(width / WHOLE.width, height / WHOLE.height);
  const boxWidth = Math.max(40, 64 * scale), boxHeight = Math.max(16, 24 * scale), radius = Math.max(3.5, 5 * scale);
  const margin = Math.max(6, radius * (1 + GROWS) + 1); // from the outermost points to the edge, at their full index too
  const step = Math.max(140 * scale, Math.min(60, (width - boxWidth) / 2));
  const far = Math.min(Math.max(35 * scale, 24), height / 2 - margin);
  const near = Math.max(23 * scale, boxHeight / 2 + radius);
  return {
    x: [-1, 0, 1].map((i) => width / 2 + i * step),
    y: height - far - margin, // at the foot of the card: its words are in the upper corners
    boxWidth, boxHeight, radius, near, far,
    font: Math.max(10, 13 * scale),
    feedback: boxWidth / 2 - Math.max(9, 12 * scale),
  };
}

/** The point a route is held at: the middle of its arc, forward above the row and back below it, or in the box. */
export function fmPoint(stage: FmStage, from: number, to: number): { x: number; y: number } {
  if (from === to) return { x: stage.x[from] + stage.feedback, y: stage.y };
  const off = Math.abs(to - from) === 2 ? stage.far : stage.near;
  return { x: (stage.x[from] + stage.x[to]) / 2, y: stage.y + (to > from ? -off : off) };
}

/** The arc of a route, from the edge of one box to that of the other through its point. */
export function fmArc(stage: FmStage, from: number, to: number): string {
  const edge = stage.y + ((to > from ? -1 : 1) * stage.boxHeight) / 2;
  const point = fmPoint(stage, from, to);
  return `M ${stage.x[from]} ${edge} Q ${point.x} ${2 * point.y - edge}, ${stage.x[to]} ${edge}`;
}
