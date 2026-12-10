// Which presets the engine would rewrite: the user's, written in an earlier
// format than today's. The factory's are only read, whatever their format.

export function isOlder(preset: { bank: string; version: number }, format: number): boolean {
  return preset.bank === 'user' && preset.version < format;
}
