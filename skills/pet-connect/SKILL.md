---
name: pet-connect
description: >-
  Hot-sync the active Antigravity Desktop App Language Server context into the
  running local AGY-Pet desktop companion so voice dispatch can create new
  sidebar conversations. Use when the user invokes /pet-connect or says AGY-Pet
  is not connected to Antigravity.
---

# Connect AGY-Pet to Antigravity Sidebar

Antigravity only exposes `ANTIGRAVITY_LS_ADDRESS` and `ANTIGRAVITY_CSRF_TOKEN`
to shell commands executed by the Antigravity AI agent (not to external shells
or the IDE bottom Terminal panel).

Run `agy-petd connect-ls` (or `./scripts/start.sh` if the daemon is not running)
via `run_command` to sync the active LS context in memory to `127.0.0.1:17388`:

```bash
if [[ -x "./daemon/bin/agy-petd" ]]; then
  ./daemon/bin/agy-petd connect-ls || ./scripts/start.sh
elif [[ -x "${HOME}/.agy-pet/daemon/bin/agy-petd" ]]; then
  "${HOME}/.agy-pet/daemon/bin/agy-petd" connect-ls || "${HOME}/.agy-pet/scripts/start.sh"
elif command -v agy-pet >/dev/null 2>&1; then
  agy-pet start
else
  echo "agy-pet installation not found" >&2
  exit 1
fi
```

Verify the output prints `LS status: connected`, then briefly confirm to the user
that the desktop pet is now connected to Antigravity's sidebar.
