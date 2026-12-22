# Contributing to AGY-Pet

Thank you for your interest in contributing to **AGY-Pet**! This guide covers local setup, repository layout, quality checks, and pull request expectations.

## Platform Support

- **macOS 13+ (Primary / Tier-1)**: Native Swift 6 (`AgyPet.app`) + Go 1.24 daemon (`agy-petd`) + optional Python/`uv` offline voice engine.
- **Windows 10/11 (Experimental)**: Go 1.24 daemon + Electron desktop client (`windows-app/`) sharing the modular Settings/Pet Web UI.

## Prerequisites

- **Go** `1.24+` (for `daemon/`)
- **Xcode / Swift 6** (macOS 13+, for `app/`)
- **Node.js** `22+` (for syntax-checking `windows-app/` and modular Web UI JS files)
- **Python 3** (for JSON validation & optional `voice-engine/` via `uv`)

## Repository Layout

```text
agy-pet/
├── app/                   # macOS native Swift 6 app + modular Settings/Pet Web UI
├── daemon/                # Go local daemon (127.0.0.1:17388), MCP server, multi-agent adapters
├── packs/                 # Built-in flagship pack (dafeiyu) + catalog.json + shared 3D libs
├── packaging/             # Distribution templates (Homebrew Cask, etc.)
├── scripts/               # Build, DMG, pack/plugin packaging, start/stop & hook scripts
├── voice-engine/          # Optional 100% local offline TTS/STT service (127.0.0.1:17389)
├── windows-app/           # Experimental Windows Electron client
├── docs/                  # Architecture, multi-agent, asset, voice, and persona guides
└── .github/               # CI workflows, release pipeline, issue & PR templates
```

## Local Development & Verification

Before opening a pull request, run the checks matching the areas you touched:

### 1. Go Daemon (`daemon/`)

```bash
go -C daemon vet ./...
go -C daemon test -race -count=1 ./...
go -C daemon build -o bin/agy-petd ./cmd/agy-petd
```

### 2. macOS App & Packaging (`app/`, `scripts/`, `packs/`)

```bash
# Build standalone AgyPet.app (embeds daemon/bin/agy-petd + packs/dafeiyu + packs/catalog.json)
APP_VERSION=0.2.0 ./app/bundle.sh
codesign --verify --deep --strict app/dist/AgyPet.app

# Build macOS DMG installer (optional)
./scripts/build-dmg.sh --version 0.2.0

# Validate shell scripts, pack catalog & plugin bundle
bash -n install.sh app/bundle.sh scripts/build-dmg.sh scripts/package-packs.sh scripts/package-plugin.sh
python3 -m json.tool packs/catalog.json >/dev/null
./scripts/package-plugin.sh /tmp/test-plugin-dist && rm -rf /tmp/test-plugin-dist
```

### 3. Web UI & Windows Client (`app/Sources/AgyPetApp/Resources/web/`, `windows-app/`)

```bash
node --check windows-app/main.js
node --check windows-app/preload-pet.js
node --check windows-app/preload-settings.js
for f in app/Sources/AgyPetApp/Resources/web/settings/*.js app/Sources/AgyPetApp/Resources/web/pet/*.js; do
  [ -f "$f" ] && node --check "$f"
done
```

## Submitting a Pull Request

1. Fork the repository and create a focused feature/fix branch from `main`.
2. Keep pull requests small and cohesive — separate refactors from behavior changes whenever possible.
3. Follow Conventional Commit style for commit messages (`feat:`, `fix:`, `refactor:`, `docs:`, `chore:`).
4. **Never commit secrets, tokens, or heavy media assets** (`.env`, `auth.token`, raw video captures, or extra multi-MB character packs outside `packs/dafeiyu/`). Optional packs are published via GitHub Releases (`packs-v1`) and referenced through `packs/catalog.json`.
5. Complete the pull request checklist and verify CI passes.

## Adding Character Packs, Personas, or Voices

- **Character Packs**: Follow [docs/ASSET_GENERATION.md](./docs/ASSET_GENERATION.md). Package packs with `./scripts/package-packs.sh` rather than committing heavy binary assets directly to Git.
- **Personas**: Follow [docs/PERSONA_GUIDE.md](./docs/PERSONA_GUIDE.md).
- **Custom Voices**: Follow [docs/VOICE_SYNTHESIS.md](./docs/VOICE_SYNTHESIS.md).

## License

By contributing to AGY-Pet, you agree that your contributions will be licensed under the [MIT License](./LICENSE).
