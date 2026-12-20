# AGY-Pet Companion Guidelines

When the user mentions their desktop pet, companion character, idle animations,
motion showcase, or the AGY-Pet panel:

- Prefer the `agy-pet` MCP tools (`pet_open_panel`, `pet_status`,
  `pet_switch_pack`, `pet_set_idle_motion`, `pet_play_motion`,
  `pet_toggle_showcase`, `pet_launch_desktop`) over manually curling
  `127.0.0.1:17388` or hand-editing `~/.agy-pet/config.json`.
- Keep all companion interactions local-first; never send user prompts, code,
  or local companion state to external cloud services.
- Do not modify or bypass lifecycle hooks (`hooks.json`) unless the user
  explicitly asks to troubleshoot hook connectivity.
- If the native macOS desktop overlay is not running and the user asks to see
  the floating pet on macOS, offer or run `pet_launch_desktop` with
  `{"action": "start"}`; on other platforms, open `pet_open_panel` instead.
