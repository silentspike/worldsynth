/** Apply/clear layout overrides to the DOM (WP-127) */
import type { LayoutData } from './types';
import { SELECTABLE_ELEMENTS, resolveElement } from './selectable-elements';

export function applyOverrides(data: LayoutData): void {
  // 1. Row order via CSS order property
  data.rowOrder.forEach((rowClass, i) => {
    const el = document.querySelector(`.${rowClass}`) as HTMLElement | null;
    if (el) el.style.order = String(i);
  });

  // 2. Row heights
  for (const [rowClass, h] of Object.entries(data.rowHeights)) {
    const el = document.querySelector(`.${rowClass}`) as HTMLElement | null;
    if (el) el.style.height = `${h}px`;
  }

  // 3. Element overrides
  for (const [id, ov] of Object.entries(data.overrides)) {
    const el = resolveElement(id);
    if (!el) continue;

    if (ov.dx !== 0 || ov.dy !== 0) {
      el.style.position = 'relative';
      el.style.left = `${ov.dx}px`;
      el.style.top = `${ov.dy}px`;
    } else {
      el.style.removeProperty('position');
      el.style.removeProperty('left');
      el.style.removeProperty('top');
    }

    if (ov.width !== null) {
      el.style.width = `${ov.width}px`;
      // Prevent flex from overriding the explicit width
      el.style.flex = 'none';
      el.style.minWidth = '0';
    } else {
      el.style.removeProperty('width');
      el.style.removeProperty('flex');
      el.style.removeProperty('min-width');
    }

    if (ov.height !== null) {
      el.style.height = `${ov.height}px`;
      el.style.flexShrink = '0';
    } else {
      el.style.removeProperty('height');
      el.style.removeProperty('flex-shrink');
    }

    if (ov.bgColor) el.style.background = ov.bgColor;
    else el.style.removeProperty('background');

    if (ov.textColor) el.style.color = ov.textColor;
    else el.style.removeProperty('color');

    if (ov.borderColor) el.style.borderColor = ov.borderColor;
    else el.style.removeProperty('border-color');

    if (ov.fontSize !== null) el.style.fontSize = `${ov.fontSize}px`;
    else el.style.removeProperty('font-size');

    if (ov.fontWeight) el.style.fontWeight = ov.fontWeight;
    else el.style.removeProperty('font-weight');

    if (ov.accentColor) {
      el.style.setProperty('--section-color', ov.accentColor);
    } else {
      el.style.removeProperty('--section-color');
    }

    if (ov.label !== null) {
      const titleEl = el.querySelector('h3, .section-title, .osc-header, .macro-label') as HTMLElement | null;
      if (titleEl) titleEl.textContent = ov.label;
    }
  }
}

export function clearAllOverrides(data: LayoutData): void {
  // Reset row orders
  for (const rowClass of data.rowOrder) {
    const el = document.querySelector(`.${rowClass}`) as HTMLElement | null;
    if (el) el.style.removeProperty('order');
  }

  // Reset row heights
  for (const rowClass of Object.keys(data.rowHeights)) {
    const el = document.querySelector(`.${rowClass}`) as HTMLElement | null;
    if (el) el.style.removeProperty('height');
  }

  // Reset element overrides
  for (const id of Object.keys(data.overrides)) {
    const el = resolveElement(id);
    if (!el) continue;
    el.style.cssText = '';
  }
}
