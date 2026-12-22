#!/usr/bin/env bash
# Package AGY-Pet character packs into release tarballs + SHA256SUMS.txt.
#
# Searches repo `packs/` and user `~/.config/agy-pet/packs/` (or custom --source dirs),
# packages each discovered pack into `dist/packs/pack-<id>.tar.gz` (with `pack.json`
# directly at the archive root so atomic extraction into `~/.config/agy-pet/packs/<id>`
# works cleanly), and writes `dist/packs/SHA256SUMS.txt`.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT_DIR="${REPO_ROOT}/dist/packs"
CATALOG_FILE="${REPO_ROOT}/packs/catalog.json"

SOURCE_DIRS=()
REQUESTED_IDS=()

usage() {
  cat <<'EOF'
Usage: scripts/package-packs.sh [options] [pack-id ...]

Options:
  --source <dir>   Add a source packs directory (may be passed multiple times).
                   Defaults to: <repo>/packs and ~/.config/agy-pet/packs
  --out-dir <dir>  Output directory (default: <repo>/dist/packs)
  -h, --help       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --source)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --source requires a directory" >&2; exit 2; }
      SOURCE_DIRS+=("$1")
      ;;
    --out-dir)
      shift
      [[ $# -gt 0 ]] || { echo "Error: --out-dir requires a directory" >&2; exit 2; }
      OUT_DIR="$1"
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      REQUESTED_IDS+=("$1")
      ;;
  esac
  shift
done

if [[ ${#SOURCE_DIRS[@]} -eq 0 ]]; then
  SOURCE_DIRS=("${REPO_ROOT}/packs" "${HOME}/.config/agy-pet/packs")
fi

mkdir -p "${OUT_DIR}"

STAGE_BASE="$(mktemp -d "${TMPDIR:-/tmp}/agy-pet-packs.XXXXXX")"
cleanup() {
  rm -rf "${STAGE_BASE}"
}
trap cleanup EXIT

canonical_id_for() {
  local raw_id="$1"
  if [[ -f "${CATALOG_FILE}" ]]; then
    python3 - "${CATALOG_FILE}" "${raw_id}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cat = json.load(f)
target = sys.argv[2]
for entry in cat.get("packs", []):
    if entry.get("id") == target or target in (entry.get("aliases") or []):
        print(entry["id"])
        sys.exit(0)
print(target)
PY
  else
    printf '%s\n' "${raw_id}"
  fi
}

aliases_for() {
  local cid="$1"
  if [[ -f "${CATALOG_FILE}" ]]; then
    python3 - "${CATALOG_FILE}" "${cid}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cat = json.load(f)
target = sys.argv[2]
for entry in cat.get("packs", []):
    if entry.get("id") == target:
        for a in entry.get("aliases") or []:
            print(a)
        break
PY
  fi
}

find_pack_dir() {
  local cid="$1"
  local candidates=("${cid}")
  local alias_name
  while IFS= read -r alias_name; do
    [[ -n "${alias_name}" ]] && candidates+=("${alias_name}")
  done < <(aliases_for "${cid}")

  local src cand
  for src in "${SOURCE_DIRS[@]}"; do
    [[ -d "${src}" ]] || continue
    for cand in "${candidates[@]}"; do
      if [[ -f "${src}/${cand}/pack.json" ]]; then
        printf '%s\n' "${src}/${cand}"
        return 0
      fi
    done
  done
  return 1
}

# Build target pack list
TARGET_IDS=()
if [[ ${#REQUESTED_IDS[@]} -gt 0 ]]; then
  for req in "${REQUESTED_IDS[@]}"; do
    cid="$(canonical_id_for "${req}")"
    TARGET_IDS+=("${cid}")
  done
else
  # Collect catalog IDs first, then any extra packs found in source dirs
  if [[ -f "${CATALOG_FILE}" ]]; then
    while IFS= read -r cid; do
      [[ -n "${cid}" ]] && TARGET_IDS+=("${cid}")
    done < <(python3 - "${CATALOG_FILE}" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    for entry in json.load(f).get("packs", []):
        print(entry["id"])
PY
)
  fi
  for src in "${SOURCE_DIRS[@]}"; do
    [[ -d "${src}" ]] || continue
    for dir in "${src}"/*; do
      [[ -d "${dir}" && -f "${dir}/pack.json" ]] || continue
      base="$(basename "${dir}")"
      [[ "${base}" == _* || "${base}" == .* ]] && continue
      cid="$(canonical_id_for "${base}")"
      already=0
      for existing in "${TARGET_IDS[@]:-}"; do
        if [[ "${existing}" == "${cid}" ]]; then
          already=1
          break
        fi
      done
      if [[ "${already}" -eq 0 ]]; then
        TARGET_IDS+=("${cid}")
      fi
    done
  done
fi

PACKAGED_FILES=()
for cid in "${TARGET_IDS[@]}"; do
  src_dir="$(find_pack_dir "${cid}" || true)"
  if [[ -z "${src_dir}" ]]; then
    echo "[package-packs] Skipping '${cid}': not found in source dirs (${SOURCE_DIRS[*]})" >&2
    continue
  fi

  stage_dir="${STAGE_BASE}/${cid}"
  mkdir -p "${stage_dir}"
  rsync -a \
    --exclude='.DS_Store' \
    --exclude='._*' \
    --exclude='video_raw/' \
    --exclude='_originals/' \
    --exclude='*.tmp' \
    "${src_dir}/" "${stage_dir}/"

  # Validate pack.json and normalize canonical id if staged from an alias directory
  python3 - "${stage_dir}/pack.json" "${cid}" <<'PY'
import json, sys
path, cid = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)
if data.get("id") != cid:
    data["id"] = cid
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write("\n")
PY

  archive_name="pack-${cid}.tar.gz"
  archive_path="${OUT_DIR}/${archive_name}"
  COPYFILE_DISABLE=1 tar -czf "${archive_path}" -C "${stage_dir}" .
  PACKAGED_FILES+=("${archive_name}")
  size_h="$(du -h "${archive_path}" | awk '{print $1}')"
  echo "[package-packs] Created ${archive_path} (${size_h}) from ${src_dir}"
done

if [[ ${#PACKAGED_FILES[@]} -eq 0 ]]; then
  echo "Error: no packs were found to package." >&2
  exit 1
fi

(
  cd "${OUT_DIR}"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${PACKAGED_FILES[@]}" > SHA256SUMS.txt
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${PACKAGED_FILES[@]}" > SHA256SUMS.txt
  else
    echo "Error: neither shasum nor sha256sum found" >&2
    exit 1
  fi
)

echo "[package-packs] Wrote ${OUT_DIR}/SHA256SUMS.txt (${#PACKAGED_FILES[@]} packs)"
cat "${OUT_DIR}/SHA256SUMS.txt"
