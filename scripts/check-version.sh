#!/usr/bin/env bash
# Verify root VERSION is synchronized across all manifests, daemon, UI, scripts, and docs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ ! -f "${REPO_ROOT}/VERSION" ]]; then
  echo "Error: root VERSION file missing" >&2
  exit 1
fi

VER="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
if [[ -z "${VER}" ]]; then
  echo "Error: root VERSION file is empty" >&2
  exit 1
fi

python3 - "${REPO_ROOT}" "${VER}" <<'PY'
import json, os, re, sys

root, ver = sys.argv[1], sys.argv[2]
errors = []

def check_json_field(rel, path_keys):
    full = os.path.join(root, rel)
    with open(full, "r", encoding="utf-8") as f:
        data = json.load(f)
    cur = data
    for k in path_keys:
        cur = cur[k]
    if str(cur) != ver:
        errors.append(f"{rel}: expected version {ver}, got {cur}")

check_json_field("plugin.json", ["version"])
check_json_field(".claude-plugin/plugin.json", ["version"])
check_json_field(".claude-plugin/marketplace.json", ["plugins", 0, "version"])
check_json_field(".cursor-plugin/plugin.json", ["version"])
check_json_field(".cursor-plugin/marketplace.json", ["plugins", 0, "version"])
check_json_field(".codex-plugin/plugin.json", ["version"])

def check_regex(rel, pattern, desc):
    full = os.path.join(root, rel)
    with open(full, "r", encoding="utf-8") as f:
        txt = f.read()
    m = re.search(pattern, txt)
    if not m:
        errors.append(f"{rel}: missing {desc}")
    elif m.group(1) != ver:
        errors.append(f"{rel}: expected {desc} {ver}, got {m.group(1)}")

check_regex("daemon/internal/model/types.go", r'const\s+Version\s*=\s*"([^"]+)"', "model.Version")
check_regex("daemon/internal/mcp/panel.html", r"appInfo:\s*\{\s*name:\s*'agy-pet-panel',\s*version:\s*'([^']+)'", "panel.html appInfo.version")
check_regex("packaging/homebrew/agy-pet.rb", r'version\s+"([^"]+)"', "homebrew cask version")
check_regex("voice-engine/pyproject.toml", r'version\s*=\s*"([^"]+)"', "voice-engine pyproject version")
check_regex("voice-engine/server.py", r'FastAPI\(title="AGY-Pet Voice Engine",\s*version="([^"]+)"\)', "voice-engine FastAPI version")
check_regex("README.md", r'AgyPet-v([0-9]+\.[0-9]+\.[0-9]+)-macos\.dmg', "README dmg version")

if os.path.exists(os.path.join(root, "packaging/homebrew/agy-pet.rb")):
    with open(os.path.join(root, "packaging/homebrew/agy-pet.rb"), "r", encoding="utf-8") as f:
        for line in f:
            stripped = line.split("#", 1)[0]
            if re.search(r'sha256\s+:no_check', stripped):
                errors.append("packaging/homebrew/agy-pet.rb: bare sha256 :no_check is forbidden")

if errors:
    for e in errors:
        sys.stderr.write(f"VERSION MISMATCH: {e}\n")
    sys.exit(1)

print(f"OK: all version sources match {ver}")
PY
