---
name: agy-pet
description: >-
  Control the AGY-Pet local desktop companion through its MCP tools and interactive
  panel. Use when the user asks to open the pet panel, check companion status,
  switch characters, pin or cycle idle motions, play an animation clip, toggle
  showcase mode, or start/stop/restart the native macOS floating pet.
---

# AGY-Pet Companion Control

Use the `agy-pet` MCP server tools to inspect and control the user's local desktop
companion without editing configuration files manually.

## Available MCP Tools

1. **`pet_open_panel`**
   - Opens the interactive AGY-Pet MCP App control panel (supports both side pane
     and full-page sidebar views).
   - Call with `{}` whenever the user asks to open the pet panel, dashboard, or UI.
2. **`pet_status`**
   - Returns daemon health (`127.0.0.1:17388`), active character pack, idle motion
     mode (`default`, `pinned`, or `carousel`), Language Server connection state,
     and available packs.
3. **`pet_switch_pack`** (`packId`)
   - Switches the active character pack (for example: `dafeiyu`, `gemini-chan`,
     `doujie-heisi`, `claude-ojou`, `gpt-dragon`, `doubao-hanpi`,
     `gemini-guofeng`, `qwen-chan`, `grok-chan`).
   - Call `pet_status` first if you need to confirm available pack IDs.
4. **`pet_set_idle_motion`** (`packId` optional, `mode`: `default|pinned|carousel`, `pin`, `clips`)
   - Configures the character's idle motion behavior:
     - `default`: smart autonomous idle behavior
     - `pinned`: keep a single animation clip active (`pin`)
     - `carousel`: cycle through a selected list of clips (`clips`)
5. **`pet_play_motion`** (`clip`, `label` optional, `packId` optional)
   - Immediately previews a specific motion clip on the desktop companion.
6. **`pet_toggle_showcase`** (`action`: `start|stop`)
   - Starts or stops cycling through all motions for the active character.
7. **`pet_launch_desktop`** (`action`: `start|stop|restart`)
   - Starts, stops, or restarts the native macOS transparent floating pet
     (`AgyPet.app` and `agy-petd`). On non-macOS systems, guide the user to use
     the interactive MCP App panel directly inside Antigravity.

## Recommended Workflow

1. Call `pet_status` when you need current state or exact pack/clip identifiers.
2. Execute the requested change (`pet_switch_pack`, `pet_set_idle_motion`,
   `pet_play_motion`, `pet_toggle_showcase`, or `pet_launch_desktop`).
3. If the user wants visual browsing or drag-free click controls, call
   `pet_open_panel` with `{}`.
4. Report the applied state concisely, including whether the local macOS desktop
   overlay is running or if it can be launched with `pet_launch_desktop`.
