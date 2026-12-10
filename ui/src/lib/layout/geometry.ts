/** Pure geometry functions for layout editor (WP-127) */

export interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

export function snap(value: number, grid: number): number {
  return Math.round(value / grid) * grid;
}

export function rectsOverlap(a: Rect, b: Rect): boolean {
  return a.x < b.x + b.w && a.x + a.w > b.x && a.y < b.y + b.h && a.y + a.h > b.y;
}

export function checkCollision(moving: Rect, siblings: Rect[]): boolean {
  for (const sib of siblings) {
    if (rectsOverlap(moving, sib)) return true;
  }
  return false;
}

export function screenToLogical(
  clientX: number,
  clientY: number,
  scalerRect: DOMRect,
  scale: number,
): { x: number; y: number } {
  return {
    x: (clientX - scalerRect.left) / scale,
    y: (clientY - scalerRect.top) / scale,
  };
}

export function domRectToRect(r: DOMRect, scalerRect: DOMRect, scale: number): Rect {
  return {
    x: (r.left - scalerRect.left) / scale,
    y: (r.top - scalerRect.top) / scale,
    w: r.width / scale,
    h: r.height / scale,
  };
}
