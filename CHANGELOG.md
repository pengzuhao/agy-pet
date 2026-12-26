# Changelog

All notable changes to **AGY-Pet** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **Full-Duplex Voice Chat, Thinking-Phase Supplement & Multi-Turn Optimization**:
  - Added `.thinking`-phase lightweight supplemental speech watch with `2.5s` pre-roll ring buffer (`VoiceSessionEngine.swift`, `AppDelegate+Voice.swift`), immediately aborting in-flight thinking (`reason: "thinking_supplement"` without polluting `companion_memory.json`) and stitching follow-up speech into the full question.
  - Aligned locked-speaker playback barge-in window (`360ms`) with `CAM++` minimum voiced duration (`0.35s`), distinguished `insufficient_speech` (`120ms` retry) from `speaker_mismatch` (`650ms` cooldown), expanded playback barge-in seed replay to `0.95s`, and deduplicated WS/HTTP abort delivery.
  - Added automatic 8-turn `persistentAGYProcess` context rotation (`daemon/internal/agy/companion.go`), async non-blocking `/cancel`, throttled per-turn warmup, and `SFSpeechRecognizer` auto-recreation after consecutive silent stalls to eliminate multi-turn lag and keep idle footprint minimal.
  - Added `chat_enter` entry-source logging (`hotkey` / `pet_button` / `menu_bar`) and `preserveIdleClock` guards so ambient noise and blocked bystanders never extend the 45s low-power watch or 90s auto-hibernate timers.
- **Selectable Companion Chat Model (`companionModel`)**:
  - Added `GET /api/companion/models` with on-demand `agy models` discovery (10-minute in-memory cache + curated fallback, zero background polling) and hot subprocess model switching preserving `companion_memory.json`.
  - Added「聊天大脑模型」dropdown + refresh controls in both macOS Settings (`settings.html` / `tab-general.js`) and the AGY MCP Plugin panel (`daemon/internal/mcp/panel.html`).
- **Read-Through Work Context & Isolated Pet Memory（「读通、写分」）**:
  - Added strictly read-only work knowledge vault recall (`daemon/internal/agy/knowledge_ro.go`, zero write syscalls, `<1ms` local work-intent gate, mtime/TTL cache, graceful no-op when no local vault is installed).
  - Added lightweight mtime-cached active IDE session context summary (`daemon/internal/agy/ide_context.go`, excluding companion's own sessions).
  - Added isolated pet long-term notebook `~/.config/agy-pet/companion_profile.json` (`0600`, max 20 concise notes) with CRUD API (`/api/companion/memory`, `/api/companion/profile/*`) and collapsible management UI in macOS Settings + quick toggles in the AGY MCP Plugin panel.
- **macOS Native App Lifecycle & Polish**:
  - Added native generated Big Sur squircle `AppIcon.icns` in `app/bundle.sh`.
  - Added Dock icon visibility toggle (`showInDock`), Launch at Login (`SMAppService.mainApp`), single-instance lock, standard macOS App/Edit/Window main menu, and in-app Relaunch & Quit actions in Settings Center and menu bar.
  - Added speech bubble & task card visual upgrades (`BubblePanelController`, `BubblePanel+Speech`, `BubblePanel+Cards`) and `AudioPlayEvent.kind` distinction for task reports vs chat.
- **Per-Phase Motion Pools & Smooth Transitions (macOS, Windows & Daemon)**:
  - Added `packWorkMotions` and `packBusyMotions` configuration fields (`daemon/internal/config/store.go`, Settings Center `角色与动作` tab, `NativeMetalPetView`, and Windows `PetWindow`) to customize working/busy motion cycles per character pack.
  - Added smooth cycle-end clip transition state machine preventing abrupt mid-motion cuts during rapid IDE hook bursts, with full pause guards when hidden (`isRenderPausedByVisibility`) to preserve 0% background CPU.
  - Added precision directional Stage FX sector overlay support with horizontal-flip alignment (`ScreenFXOverlayController`, `NativeMetalPetView`, `PetPanelController`).

### Fixed
- **Voice Chat Reliability & Anti-Hallucination**:
  - Fixed `Qwen3-ASR` hotword-echo hallucination on non-speech ambient audio (`voice-engine/stt.py`, `voice-engine/server.py`) with automatic dynamic speaker-lock rollback.
  - Fixed stale `SFSpeechRecognizer` draft lag causing premature mid-sentence commits (`SmartEndpointEngine.swift`) and hardened quiet-meeting / one-way task-report playback so VPIO never lazily touches `inputNode` when mic capture is off.
  - Fixed 3 undefined CSS variables (`--card-border`, `--text-sub`, `--green`) in `app/Sources/AgyPetApp/Resources/web/settings/styles.css` and synced new companion/speaker fields in `windows-app/Models/DaemonModels.cs`.
- **Security Hardening (OWASP Top 10)**:
  - Fixed Windows SAPI PowerShell command injection (`voice-engine/server.py`) by passing rate/output via environment variables and text via `stdin`, and added `--backend sapi` CLI option.
  - Fixed macOS `say` argument injection (`voice-engine/server.py`) by feeding text via `-f -` on `stdin`.
  - Added `Origin` rejection middleware (HTTP 403) and streaming 24 MiB body cap on `/stt/transcribe` in `voice-engine/server.py`.
  - Fixed `WKWebView` JS injection in `SettingsWindowController.swift` (`callAsyncJavaScript` with `JSON.parse`) and enforced `isSafePreviewSegment` + segment URL encoding on daemon preview video fallback.
  - Fixed Stored XSS on `pack.accent` in `daemon/internal/mcp/panel.html` with strict `#RRGGBB` hex validation and escaping.
  - Enforced `allowedPackFileExts` in `ExtractSafeTarGz` and unique backup directory naming in `daemon/internal/packs/catalog.go`.
  - Hardened `scripts/flow_batch_server.py` with explicit `Origin` allowlist, symlink-safe `/anchor/` checks, catalog character validation, atomic temp files, and MP4 `ftyp` magic verification.
- **Cross-Platform Reliability & Bug Fixes**:
  - Fixed nil-pointer dereference in `DeleteCustomPack` (`daemon/internal/packs/pack_importer.go`) and fixed `handleVoiceWarmup` skipping TTS when `target == "both"` (`daemon/internal/server/voice_handlers.go`).
  - Fixed broken toggle CSS classes (`.switch`/`.slider` → `.toggle`/`.toggle-track`) for Dock and Launch-at-Login controls in `settings.html` and hid the macOS lifecycle heading on Windows.
  - Fixed `relaunchApplication` re-entrancy/path checks, launch-time anti-screenshare ordering, and `SMAppService` `.requiresApproval` feedback in `AppDelegate+Lifecycle.swift`.
  - Fixed Windows `PetWindow.xaml.cs` video stage `sync()` ignoring idle/speed config updates, `oncanplay` crossfade flicker, `requestSmoothTransition` stall, `packSignatureClips` selection, pre-ready `UpdateTasks` caching, and `DaemonModels.cs` schema parity (`AudioPlayEvent.Kind`, `PackCatalogEntry.Aliases`).
  - Updated `voice-engine/test_smoke.py` cue duration upper bound (`2200ms`) to match current expressive multi-syllable voice cues.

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
