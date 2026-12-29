#!/usr/bin/env bash
# AGY Pet MCP server launcher.
# Resolves a locally installed agy-petd binary or downloads the matching
# GitHub Release binary on demand into ${PLUGIN_DATA}/bin/agy-petd, then
# execs `agy-petd --mcp`. All log messages go to stderr to keep stdio clean.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="${PLUGIN_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
DATA_DIR="${PLUGIN_DATA:-${HOME}/.local/share/agy-pet}"
DAEMON_URL="${AGY_PET_DAEMON_URL:-http://127.0.0.1:17388}"
RELEASE_REPO="${AGY_PET_RELEASE_REPO:-pengzuhao/agy-pet}"
RELEASE_VERSION="${AGY_PET_VERSION:-latest}"
RELEASE_MIRROR="${AGY_PET_RELEASE_MIRROR:-}"

# Parse --data-dir if passed in args so we do not duplicate flags.
PASS_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --data-dir)
      if [[ $# -ge 2 ]]; then
        DATA_DIR="$2"
        shift 2
        continue
      fi
      ;;
    --data-dir=*)
      DATA_DIR="${1#--data-dir=}"
      shift
      continue
      ;;
  esac
  PASS_ARGS+=("$1")
  shift
done

log() {
  printf '[agy-pet] %s\n' "$*" >&2
}

find_existing_binary() {
  local candidates=(
    "${AGY_PET_DAEMON_BIN:-}"
    "${AGY_PETD_BIN:-}"
    "$(command -v agy-petd 2>/dev/null || true)"
    "$(command -v agy-petd.exe 2>/dev/null || true)"
    "${PLUGIN_ROOT}/daemon/bin/agy-petd"
    "${PLUGIN_ROOT}/daemon/bin/agy-petd.exe"
    "${SCRIPT_DIR}/../../daemon/bin/agy-petd"
    "${SCRIPT_DIR}/../../daemon/bin/agy-petd.exe"
    "${HOME}/.agy-pet/daemon/bin/agy-petd"
    "${HOME}/.agy-pet/daemon/bin/agy-petd.exe"
    "${HOME}/.local/bin/agy-petd"
    "${HOME}/.local/bin/agy-petd.exe"
    "/Applications/AgyPet.app/Contents/Helpers/agy-petd"
    "${DATA_DIR}/bin/agy-petd"
    "${DATA_DIR}/bin/agy-petd.exe"
  )
  if [[ -n "${LOCALAPPDATA:-}" ]]; then
    local localappdata_unix="${LOCALAPPDATA}"
    if command -v cygpath >/dev/null 2>&1; then
      localappdata_unix="$(cygpath -u "${LOCALAPPDATA}" 2>/dev/null || printf '%s' "${LOCALAPPDATA}")"
    fi
    candidates+=("${localappdata_unix%/}/AgyPet/bin/agy-petd.exe")
  fi
  local candidate
  for candidate in "${candidates[@]}"; do
    if [[ -n "${candidate}" && -x "${candidate}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

DOWNLOAD_LOCK_DIR=""
DOWNLOAD_TMP_CHECKSUMS=""
cleanup_download_lock() {
  if [[ -n "${DOWNLOAD_TMP_CHECKSUMS}" ]]; then
    rm -f "${DOWNLOAD_TMP_CHECKSUMS}" 2>/dev/null || true
    DOWNLOAD_TMP_CHECKSUMS=""
  fi
  if [[ -n "${DOWNLOAD_LOCK_DIR}" ]]; then
    rm -rf "${DOWNLOAD_LOCK_DIR}" 2>/dev/null || true
    DOWNLOAD_LOCK_DIR=""
  fi
}
trap cleanup_download_lock EXIT

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print tolower($1)}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print tolower($1)}'
    return 0
  fi
  if command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "${file}" | awk '{print tolower($NF)}'
    return 0
  fi
  return 1
}

lookup_sha256_in_file() {
  local checksums_file="$1"
  local asset="$2"
  awk -v target="${asset}" '
    {
      hash = tolower($1)
      if (hash !~ /^[0-9a-f]{64}$/) next
      if (NF == 1) {
        # Bare single-asset .sha256 file
        print hash
        exit
      }
      fname = $2
      sub(/^\*/, "", fname)
      sub(/^\.\//, "", fname)
      if (fname == target) {
        print hash
        exit
      }
    }
  ' "${checksums_file}"
}

verify_downloaded_sha256() {
  local asset="$1"
  local tmp_bin="$2"
  local base_url="$3"
  local cached_manifest="$4"

  if [[ "${AGYPET_ALLOW_UNVERIFIED_DOWNLOAD:-0}" == "1" ]]; then
    log "WARNING: skipping SHA256 verification for ${asset} because AGYPET_ALLOW_UNVERIFIED_DOWNLOAD=1"
    return 0
  fi

  local expected_sha=""
  if [[ -n "${cached_manifest}" && -s "${cached_manifest}" ]]; then
    expected_sha="$(lookup_sha256_in_file "${cached_manifest}" "${asset}" || true)"
  fi

  # Fallback to per-asset .sha256 file if not present in the release checksum manifest.
  if [[ -z "${expected_sha}" ]]; then
    local per_asset_file="${tmp_bin}.sha256"
    if curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 -o "${per_asset_file}" "${base_url}/${asset}.sha256" 2>/dev/null; then
      if [[ -s "${per_asset_file}" ]]; then
        expected_sha="$(lookup_sha256_in_file "${per_asset_file}" "${asset}" || true)"
      fi
    fi
    rm -f "${per_asset_file}" 2>/dev/null || true
  fi

  if [[ ! "${expected_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    log "refusing to install ${asset}: unable to obtain valid SHA256 checksum from release (set AGYPET_ALLOW_UNVERIFIED_DOWNLOAD=1 to override)"
    return 1
  fi

  local actual_sha=""
  if ! actual_sha="$(compute_sha256 "${tmp_bin}")" || [[ ! "${actual_sha}" =~ ^[0-9a-f]{64}$ ]]; then
    log "refusing to install ${asset}: no sha256sum/shasum/openssl tool available for verification"
    return 1
  fi

  if [[ "${actual_sha}" != "${expected_sha}" ]]; then
    log "SHA256 checksum mismatch for ${asset}: expected ${expected_sha}, got ${actual_sha}"
    return 1
  fi

  log "verified SHA256 checksum for ${asset} (${actual_sha})"
  return 0
}

download_binary() {
  local os arch bin_ext asset_names url dest_dir dest_bin tmp_bin
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  bin_ext=""

  case "${arch}" in
    arm64|aarch64) arch="arm64" ;;
    x86_64|amd64)  arch="amd64" ;;
    *)
      log "unsupported architecture: ${arch}"
      return 1
      ;;
  esac

  case "${os}" in
    darwin)
      asset_names=("agy-petd-darwin-${arch}" "agy-petd-darwin-universal")
      ;;
    linux)
      asset_names=("agy-petd-linux-${arch}")
      ;;
    mingw*|msys*|cygwin*)
      bin_ext=".exe"
      asset_names=("agy-petd-windows-${arch}.exe" "agy-petd-win-${arch}.exe")
      ;;
    *)
      log "unsupported OS for automatic binary download: ${os}"
      return 1
      ;;
  esac

  if ! command -v curl >/dev/null 2>&1; then
    log "curl is required to download agy-petd automatically"
    return 1
  fi

  dest_dir="${DATA_DIR}/bin"
  dest_bin="${dest_dir}/agy-petd${bin_ext}"
  DOWNLOAD_LOCK_DIR="${dest_dir}/.download.lock"
  mkdir -p "${dest_dir}"

  # Simple lock to prevent concurrent downloads from racing.
  local waited=0
  while ! mkdir "${DOWNLOAD_LOCK_DIR}" 2>/dev/null; do
    if [[ -x "${dest_bin}" ]]; then
      DOWNLOAD_LOCK_DIR=""
      printf '%s\n' "${dest_bin}"
      return 0
    fi
    waited=$((waited + 1))
    if [[ "${waited}" -ge 60 ]]; then
      rm -rf "${DOWNLOAD_LOCK_DIR}" 2>/dev/null || true
      break
    fi
    sleep 0.5
  done

  if [[ -x "${dest_bin}" ]]; then
    cleanup_download_lock
    printf '%s\n' "${dest_bin}"
    return 0
  fi

  local primary_base_url
  if [[ "${RELEASE_VERSION}" == "latest" ]]; then
    primary_base_url="https://github.com/${RELEASE_REPO}/releases/latest/download"
  else
    primary_base_url="https://github.com/${RELEASE_REPO}/releases/download/${RELEASE_VERSION}"
  fi

  local base_urls=("${primary_base_url}")
  if [[ -n "${RELEASE_MIRROR}" ]]; then
    local raw_mirrors="${RELEASE_MIRROR//,/ }"
    local mirror_url
    for mirror_url in ${raw_mirrors}; do
      mirror_url="${mirror_url%/}"
      if [[ "${mirror_url}" == https://* ]]; then
        base_urls+=("${mirror_url}")
      else
        log "ignoring non-HTTPS mirror URL: ${mirror_url}"
      fi
    done
  fi

  local base_url checksums_manifest asset
  for base_url in "${base_urls[@]}"; do
    checksums_manifest=""
    if [[ "${AGYPET_ALLOW_UNVERIFIED_DOWNLOAD:-0}" != "1" ]]; then
      DOWNLOAD_TMP_CHECKSUMS="${dest_dir}/.SHA256SUMS.tmp.$$"
      local manifest_name
      for manifest_name in "SHA256SUMS.txt" "checksums.txt"; do
        if curl -fsSL --proto '=https' --connect-timeout 10 --max-time 30 -o "${DOWNLOAD_TMP_CHECKSUMS}" "${base_url}/${manifest_name}" 2>/dev/null; then
          if [[ -s "${DOWNLOAD_TMP_CHECKSUMS}" ]]; then
            checksums_manifest="${DOWNLOAD_TMP_CHECKSUMS}"
            break
          fi
        fi
        rm -f "${DOWNLOAD_TMP_CHECKSUMS}" 2>/dev/null || true
      done
    fi

    for asset in "${asset_names[@]}"; do
      url="${base_url}/${asset}"
      tmp_bin="${dest_dir}/.agy-petd.tmp.$$"
      log "downloading ${asset} from ${url}..."
      if curl -fsSL --proto '=https' --connect-timeout 10 --max-time 120 -o "${tmp_bin}" "${url}" >&2; then
        if [[ -s "${tmp_bin}" ]]; then
          if verify_downloaded_sha256 "${asset}" "${tmp_bin}" "${base_url}" "${checksums_manifest}"; then
            chmod 0755 "${tmp_bin}"
            mv -f "${tmp_bin}" "${dest_bin}"
            cleanup_download_lock
            log "installed agy-petd to ${dest_bin}"
            printf '%s\n' "${dest_bin}"
            return 0
          fi
        fi
      fi
      rm -f "${tmp_bin}" 2>/dev/null || true
    done
    if [[ -n "${DOWNLOAD_TMP_CHECKSUMS}" ]]; then
      rm -f "${DOWNLOAD_TMP_CHECKSUMS}" 2>/dev/null || true
      DOWNLOAD_TMP_CHECKSUMS=""
    fi
  done

  cleanup_download_lock
  log "failed to download agy-petd from https://github.com/${RELEASE_REPO}/releases"
  log "install locally via https://github.com/${RELEASE_REPO} or set AGY_PET_DAEMON_BIN (or AGY_PET_RELEASE_MIRROR)"
  return 1
}

DAEMON_BIN="$(find_existing_binary || true)"
if [[ -z "${DAEMON_BIN}" ]]; then
  DAEMON_BIN="$(download_binary)"
fi

REPO_ROOT="${AGY_PET_REPO_ROOT:-}"
if [[ -z "${REPO_ROOT}" ]]; then
  if [[ -d "${HOME}/.agy-pet/packs" ]]; then
    REPO_ROOT="${HOME}/.agy-pet"
  elif [[ -d "${PLUGIN_ROOT}/packs" ]]; then
    REPO_ROOT="${PLUGIN_ROOT}"
  elif [[ -d "${SCRIPT_DIR}/../../packs" ]]; then
    REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  else
    REPO_ROOT="${DATA_DIR}"
  fi
fi

mkdir -p "${DATA_DIR}"

if [[ ${#PASS_ARGS[@]} -gt 0 ]]; then
  exec "${DAEMON_BIN}" --mcp --repo-root "${REPO_ROOT}" --data-dir "${DATA_DIR}" --daemon-url "${DAEMON_URL}" "${PASS_ARGS[@]}"
else
  exec "${DAEMON_BIN}" --mcp --repo-root "${REPO_ROOT}" --data-dir "${DATA_DIR}" --daemon-url "${DAEMON_URL}"
fi
