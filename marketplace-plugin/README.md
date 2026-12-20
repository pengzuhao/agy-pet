# DeskPaw Companion

**DeskPaw Companion** is a lightweight, 100% local-first coding buddy plugin for Antigravity. It brings an interactive companion control panel directly into your side pane and sidebar, bridges agent lifecycle events to a local companion daemon, and optionally pairs with a native macOS floating desktop pet.

## Features

- **Interactive MCP App Panel**: Open the companion dashboard from the side pane (`+`) or sidebar to inspect live status, switch companion packs, pin an idle animation, or configure a custom motion carousel.
- **Non-Blocking Lifecycle Hooks**: Forwards session, invocation, and tool lifecycle events to your local companion daemon (`127.0.0.1:17388`) with instant fail-open behavior so your IDE is never slowed down or blocked.
- **Zero-Bloat Binary Bootstrap**: Ships without heavy media or binaries. On first launch, `scripts/mcp-server.sh` automatically detects an existing local `agy-petd` installation or downloads the matching release binary on demand into `${PLUGIN_DATA}`.
- **100% Local & Privacy-First**: Runs entirely on localhost with zero cloud LLM APIs, zero telemetry, and zero external data collection.

## Available MCP Tools

| Tool | Purpose |
| --- | --- |
| `pet_open_panel` | Opens the interactive DeskPaw Companion panel (side pane or sidebar) |
| `pet_status` | Checks daemon health, active companion pack, and motion settings |
| `pet_switch_pack` | Switches the active local companion pack |
| `pet_set_idle_motion` | Sets `default`, `pinned`, or `carousel` idle motion behavior |
| `pet_play_motion` | Previews a specific animation clip on demand |
| `pet_toggle_showcase` | Starts or stops cycling through all animations |
| `pet_launch_desktop` | Starts, stops, or restarts the optional macOS desktop overlay |

## Optional Native macOS Companion

DeskPaw works out of the box inside Antigravity via its MCP App panel. If you also want the transparent floating macOS desktop companion and local voice interaction, install the full open-source app from the project repository:

- Repository & Releases: <https://github.com/pengzuhao/agy-pet>

## Configuration & Environment Variables

- `DESK_PAW_DAEMON_URL` / `AGY_PET_DAEMON_URL`: Override the local daemon URL (default: `http://127.0.0.1:17388`).
- `DESK_PAW_DAEMON_BIN` / `AGY_PETD_BIN`: Point directly to a custom `agy-petd` binary.
- `DESK_PAW_RELEASE_REPO`: Override the GitHub release repository used for on-demand binary download (default: `pengzuhao/agy-pet`).
- `DESK_PAW_VERSION`: Pin a specific release tag (default: `latest`).

## License

MIT License.
