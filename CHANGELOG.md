# Changelog

All notable changes to **AGY-Pet** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-22

Major open-source architecture cleanup, repository slimming, and standalone macOS single-app packaging. The pre-refactor monolithic snapshot (including all 9 packs in Git history) is archived under tag `v3.0-pre-refactor` / branch `milestone/v3.0`.

### Added
- **Standalone `AgyPet.app` & `.dmg` distribution**:
  - `app/bundle.sh` now supports `APP_VERSION` (default `0.2.0`) and embeds `agy-petd`, the built-in flagship pack (`packs/dafeiyu`), and `packs/catalog.json` directly into `AgyPet.app/Contents/Resources/packs/`.
  - `scripts/build-dmg.sh` builds compressed drag-to-Applications macOS `.dmg` installers using native `hdiutil` with zero third-party dependencies.
  - `packaging/homebrew/agy-pet.rb` Homebrew Cask template pointing to GitHub Releases `.dmg`.
- **Pack Catalog & On-Demand Pack Installer**:
  - `packs/catalog.json` cataloging the built-in flagship pack (`dafeiyu`) and 8 optional downloadable packs (`packs-v1` release assets), including canonical alias mapping (`doujie` ↔ legacy ID).
  - `scripts/package-packs.sh` to package packs from `packs/` or `~/.config/agy-pet/packs/` into `dist/packs/pack-<id>.tar.gz` + `SHA256SUMS.txt`.
  - Daemon `GET /api/packs/catalog` and `POST /api/packs/install` endpoints with strict archive safety checks (blocking path traversal, symlinks, absolute paths, and oversized archives) and standalone bundle pack discovery.
- **Single Source of Truth Plugin Packaging**:
  - `scripts/package-plugin.sh` builds and validates `dist/desk-paw-plugin.zip` directly from root manifests (`plugin.json`, `hooks.json`, `mcp_config.json`, `rules/`, `skills/`) and `scripts/plugin/`.
- **Standard Open-Source Governance & Documentation**:
  - Added `CONTRIBUTING.md`, `SECURITY.md`, `CHANGELOG.md`, and `.github/` issue & PR templates.
  - Streamlined `README.md` with 30-second `.dmg`/Homebrew/`install.sh` quickstart and clear macOS First / Windows Experimental positioning.

### Changed
- **Repository slimmed by ~160 MB**: Kept `packs/dafeiyu/` as the built-in flagship pack in Git and moved the other 8 optional character packs to on-demand download via `packs/catalog.json`.
- **Upgraded `install.sh`**: Downloads prebuilt standalone `AgyPet.app.zip` / `agy-petd` from GitHub Releases by default and falls back cleanly to source build when no release is available or `--from-source` is specified; `--lite` and `--full` modes continue working seamlessly.
- **Modularized Go Daemon & Swift 6 App / Web UI**:
  - Split monolithic Go `daemon/internal/server/server.go` into focused files (`server.go`, `sse_hub.go`, `ls_handlers.go`, `voice_handlers.go`, `pack_handlers.go`) with graceful Antigravity LS degradation and MCP reconnect hints.
  - Split monolithic Swift controllers and `settings.html` / `pet.html` into clean Swift extensions and modular CSS/JS assets.
- **CI & Release Workflows**:
  - Updated `.github/workflows/release.yml` to build and publish `AgyPet-v*-macos.dmg`, `AgyPet.app.zip`, `desk-paw-plugin.zip`, multi-arch `agy-petd-*`, and `SHA256SUMS.txt`.
  - Updated `.github/workflows/ci-cross-platform.yml` to validate shell scripts, `packs/catalog.json`, inline HTML scripts, and all modular Settings/Pet `.js` files.

### Removed
- Removed duplicated `marketplace-plugin/` directory (unique portable scripts preserved under `scripts/plugin/`).
- Removed 8 optional pack media folders from Git tracking (archived on `milestone/v3.0` / `v3.0-pre-refactor` and installable on demand via `packs/catalog.json`).

## [0.1.0] - 2026-12-18

Initial open-source release of AGY-Pet.

### Added
- Native macOS Swift 6 floating companion (`AgyPet.app`) with Metal NV12 stacked-alpha video rendering, dual `NSPanel` layout, menu bar controls, and Settings Center.
- Cross-platform Go local daemon (`agy-petd`) supporting lifecycle hooks, SSE state streaming, stdio MCP server, and multi-agent integration (Antigravity, Claude Code, Codex, Cursor, WorkBuddy, DSH, Generic).
- Optional 100% local offline voice engine (`voice-engine`) with MLX / Kokoro / Sherpa / macOS `say` TTS backends, local STT, 6 personas, and 7 voices.
- Experimental Windows 10/11 Electron desktop client (`windows-app/`).
- 21 local hardware & foreground scene awareness monitors with 6-tier priority arbitration.
