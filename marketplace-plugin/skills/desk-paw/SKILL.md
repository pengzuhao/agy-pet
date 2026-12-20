---
name: desk-paw
description: >-
  Control DeskPaw Companion via its MCP tools and interactive control panel.
  Use when the user asks to open the companion panel, check local daemon status,
  switch companion packs, pin or cycle idle animations, preview a motion clip,
  toggle motion showcase mode, or start/stop/restart the desktop companion.
---

# DeskPaw Companion Control

Use the `desk-paw` MCP server tools to inspect and control the user's local
desktop companion cleanly through structured tool calls.

## Available MCP Tools

1. **`pet_open_panel`**
   - Opens the interactive DeskPaw Companion panel inside Antigravity (side pane
     and sidebar views). Call with `{}` whenever the user asks to open the
     companion dashboard or visual controls.
2. **`pet_status`**
   - Inspects local daemon health (`127.0.0.1:17388`), active pack, idle motion
     configuration (`default`, `pinned`, `carousel`), Language Server link
     state, and installed packs.
3. **`pet_switch_pack`** (`packId`)
   - Switches the active local companion pack. Call `pet_status` first to verify
     installed pack IDs.
4. **`pet_set_idle_motion`** (`packId` optional, `mode`: `default|pinned|carousel`, `pin`, `clips`)
   - Updates idle animation behavior:
     - `default`: smart autonomous idle behavior
     - `pinned`: keep a single motion clip pinned (`pin`)
     - `carousel`: cycle through a chosen list of clips (`clips`)
5. **`pet_play_motion`** (`clip`, `label` optional, `packId` optional)
   - Triggers an immediate preview of a single motion clip.
6. **`pet_toggle_showcase`** (`action`: `start|stop`)
   - Starts or stops a full animation showcase loop.
7. **`pet_launch_desktop`** (`action`: `start|stop|restart`)
   - Starts, stops, or restarts the optional native macOS floating companion
     when installed locally; on other platforms, guide the user to the
     in-IDE interactive panel (`pet_open_panel`).

## Workflow

1. Call `pet_status` first when you need to discover available packs or clips.
2. Invoke the requested control tool (`pet_switch_pack`, `pet_set_idle_motion`,
   `pet_play_motion`, `pet_toggle_showcase`, or `pet_launch_desktop`).
3. Open `pet_open_panel` with `{}` whenever the user prefers visual selection.
4. Summarize the applied change concisely and never expose or send local state
   outside localhost.
