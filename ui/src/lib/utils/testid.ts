/** Converts a label to a kebab-case test identifier.
 *  "OSC 1 Detune" → "osc-1-detune"
 *  "Filter Cutoff" → "filter-cutoff"
 */
export function slugify(label: string): string {
  return label.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '');
}
