"""Bundle a TypeScript file of the UI for node, so that a Python test can run the UI's own code.

The bundler is the esbuild the UI's vite brings. It is found through vite
and not under `ui/node_modules/.bin`: pnpm puts only the tools the UI
names itself there, and on a fresh install (the CI) esbuild is not among them.
"""
import os
import shutil
import subprocess
from pathlib import Path

UI = Path(__file__).parent / "ui"

_BUNDLE = (
    "const path = require('path'); const { createRequire } = require('module');"
    "const fromUi = createRequire(path.join(process.argv[1], 'package.json'));"
    "const fromVite = createRequire(fromUi.resolve('vite/package.json'));"
    "fromVite('esbuild').buildSync({ entryPoints: [process.argv[2]], bundle: true, format: 'cjs', platform: 'node',"
    " alias: { '$lib': './src/lib' }, outfile: process.argv[3], logLevel: 'error' });"
)


def node() -> str:
    """Node as the tests call it: $NODE, else the one in the PATH."""
    found = shutil.which(os.environ.get("NODE") or "node")
    if found is None:
        raise RuntimeError("no Node: set NODE to its binary or put node into the PATH (26 as in CI)")
    return found


def bundle(entry: str, outfile: Path) -> None:
    """Bundle `entry` (a path below `ui/`) into `outfile` as a CommonJS module."""
    subprocess.run([node(), "-e", _BUNDLE, str(UI), entry, str(outfile)], cwd=UI, check=True)
