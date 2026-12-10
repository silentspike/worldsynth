/** Layout Editor type definitions (WP-127) — dev-only tool */

export interface LayoutOverride {
  dx: number;
  dy: number;
  width: number | null;
  height: number | null;
  accentColor: string | null;
  bgColor: string | null;
  textColor: string | null;
  borderColor: string | null;
  fontSize: number | null;
  fontWeight: 'normal' | 'bold' | null;
  label: string | null;
}

export interface LayoutData {
  version: 1;
  rowOrder: string[];
  rowHeights: Record<string, number>;
  overrides: Record<string, LayoutOverride>;
}

export interface SelectionState {
  selectedIds: string[];
  hoveredId: string | null;
}

export interface DragState {
  type: 'move' | 'resize' | 'row-reorder' | 'row-height';
  elementId: string;
  startX: number;
  startY: number;
  startRect: DOMRect;
  resizeCorner?: 'nw' | 'ne' | 'sw' | 'se';
  originalOverride: LayoutOverride;
}

export interface SelectableElement {
  selector: string;
  label: string;
  level: 'row' | 'panel' | 'component' | 'control' | 'label' | 'header-element';
}

export interface TextEditState {
  elementId: string;
  x: number;
  y: number;
  value: string;
  fontSize: number;
  bold: boolean;
}

export const DEFAULT_OVERRIDE: LayoutOverride = {
  dx: 0,
  dy: 0,
  width: null,
  height: null,
  accentColor: null,
  bgColor: null,
  textColor: null,
  borderColor: null,
  fontSize: null,
  fontWeight: null,
  label: null,
};

export const DEFAULT_ROW_ORDER = ['row-osc', 'row-shaping', 'row-mod', 'row-fx'];

export function createEmptyLayoutData(): LayoutData {
  return {
    version: 1,
    rowOrder: [...DEFAULT_ROW_ORDER],
    rowHeights: {},
    overrides: {},
  };
}
