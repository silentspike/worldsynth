/** Long enough for a screen reader to notice the region emptied. */
const ANNOUNCE_GAP_MS = 50;

let reducedMotion = $state(false);
let announcements = $state('');
let highContrast = $state(false);
let colorblind = $state(false);
let uiScale = $state(100);

export const a11yStore = {
  get reducedMotion() { return reducedMotion; },
  get announcements() { return announcements; },
  get highContrast() { return highContrast; },
  get colorblind() { return colorblind; },
  get uiScale() { return uiScale; },
  /** Said by a screen reader (the live region in App.svelte). The region is
   *  emptied first: a live region speaks changes, and the same message
   *  twice ("Layer A" after "Layer A") was said once. */
  announce(msg: string): void {
    announcements = '';
    setTimeout(() => {
      announcements = msg;
    }, ANNOUNCE_GAP_MS);
  },
  toggleHighContrast(): void {
    highContrast = !highContrast;
    document.documentElement.setAttribute('data-high-contrast', String(highContrast));
  },
  toggleColorblind(): void {
    colorblind = !colorblind;
    document.documentElement.setAttribute('data-colorblind', String(colorblind));
  },
  setScale(scale: number): void {
    uiScale = scale;
    if (scale === 100) {
      document.documentElement.removeAttribute('data-scale');
    } else {
      document.documentElement.setAttribute('data-scale', String(scale));
    }
  },
  init(): void {
    reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  }
};
