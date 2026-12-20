# DeskPaw Companion Guidelines

When the user asks to inspect, customize, or animate their DeskPaw Companion:

- Use the `desk-paw` MCP tools (`pet_open_panel`, `pet_status`,
  `pet_switch_pack`, `pet_set_idle_motion`, `pet_play_motion`,
  `pet_toggle_showcase`, `pet_launch_desktop`) instead of manually editing
  local configuration files or issuing raw curl commands to `127.0.0.1:17388`.
- Keep all companion data strictly local; never send prompts, workspace files,
  or companion state to external cloud services.
- Do not disable or edit the bundled lifecycle hooks (`hooks.json`) unless the
  user explicitly asks to debug hook forwarding.
- If the local desktop overlay is unavailable on the user's platform, direct
  them to the interactive MCP App panel via `pet_open_panel`.
