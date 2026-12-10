/** Whether `file`, a path or a name, is the file the engine names; '' and null are none. */
export function sameFile(file: string, name: string | null): boolean {
  return file.slice(file.lastIndexOf('/') + 1) === (name ?? '');
}
