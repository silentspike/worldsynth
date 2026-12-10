# Contributing

Thank you for considering contributing to WorldSynth.

## Development Setup

### Requirements
- [Zig 0.15.2](https://ziglang.org/download/)
- [Node.js 26](https://nodejs.org/) with pnpm
- Linux with JACK or PipeWire

### Build & Test
```bash
# DSP backend
zig build
zig build test

# UI
cd ui
pnpm install
pnpm run build
pnpm run check
```

## How to Contribute

### Reporting Bugs
- Open an issue
- Include steps to reproduce with exact commands
- Include expected vs actual behavior (measurable)

### Suggesting Features
- Open an issue
- Describe the problem you are solving, not just the solution

### Pull Requests

1. Fork the repository
2. Create a feature branch: `git checkout -b feat/my-feature`
3. Make your changes
4. Run all quality gates:
   ```bash
   zig build
   zig build test
   cd ui && pnpm run build
   cd ui && pnpm run check
   ```
5. Commit using [Conventional Commits](https://www.conventionalcommits.org/):
   - `feat: add wavetable morph curves`
   - `fix: resolve SVF filter stability at low cutoff`
   - `docs: update MIDI configuration guide`
6. Push and create a Pull Request against `main`: what changes, and how to check it. Its title follows the same
   convention

### Commit Convention

| Prefix | Usage |
|--------|-------|
| `feat` | New feature |
| `fix` | Bug fix |
| `docs` | Documentation only |
| `style` | Formatting, no code change |
| `refactor` | Code refactoring |
| `perf` | Performance improvement |
| `test` | Adding or updating tests |
| `build` | Build system or dependencies |
| `ci` | CI/CD configuration |
| `chore` | Other maintenance |
| `deps` | Dependency updates |
| `security` | Security fixes |

### Code Style

- **Zig**: `snake_case` for functions/variables, `PascalCase` for types
- **Svelte/TypeScript**: `PascalCase` for components, `camelCase` for functions
- **CSS**: `kebab-case`
- Run linters before committing
- Follow existing code patterns

### Audio Thread Rules

Code running in the audio thread must:
- Never allocate heap memory
- Never use blocking calls (mutex, file I/O)
- Use preallocated buffers and arenas
- Process in 128-sample blocks with `@Vector` SIMD

## License

By contributing, you agree that your contributions will be licensed under the project's proprietary license. See [LICENSE](LICENSE) for details.
