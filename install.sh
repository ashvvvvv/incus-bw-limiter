#!/usr/bin/env bash
set -euo pipefail

REPO_RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/ashvvvvv/incus-bw-limiter/main}"
BIN_PATH="/usr/local/bin/incus-bw-limiter"
CFG_DIR="/etc/incus-bw-limiter"
CFG_PATH="${CFG_DIR}/config.json"
STATE_DIR="/var/lib/incus-bw-limiter"
SERVICE_PATH="/etc/systemd/system/incus-bw-limiter.service"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo bash install.sh)." >&2
  exit 1
fi

if [[ "${1:-}" == "--uninstall" || "${1:-}" == "uninstall" ]]; then
  echo "Stopping incus-bw-limiter and restoring all containers to plan bandwidth..."
  systemctl stop incus-bw-limiter.service 2>/dev/null || true
  systemctl disable incus-bw-limiter.service 2>/dev/null || true
  if [[ -x "${BIN_PATH}" ]]; then
    "${BIN_PATH}" restore-all 2>/dev/null || true
  fi
  rm -f "${SERVICE_PATH}" "${BIN_PATH}"
  systemctl daemon-reload
  echo "Uninstalled binary and systemd unit."
  echo "Config (${CFG_DIR}) and state (${STATE_DIR}) were preserved; remove them manually if no longer needed."
  exit 0
fi

for cmd in python3 tc systemctl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
done

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

fetch_file() {
  local filename="$1"
  local dest="$2"
  if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/${filename}" ]]; then
    cp "${SCRIPT_DIR}/${filename}" "${dest}"
  else
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${REPO_RAW_BASE}/${filename}" -o "${dest}"
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "${dest}" "${REPO_RAW_BASE}/${filename}"
    else
      echo "Neither curl nor wget is installed." >&2
      exit 1
    fi
  fi
}

mkdir -p /usr/local/bin "${CFG_DIR}" "${STATE_DIR}"

fetch_file "incus-bw-limiter" "${BIN_PATH}"
chmod 0755 "${BIN_PATH}"

if [[ ! -f "${CFG_PATH}" ]]; then
  fetch_file "config.example.json" "${CFG_PATH}"
  chmod 0644 "${CFG_PATH}"
  echo "Created default config: ${CFG_PATH}"
else
  echo "Preserved existing config: ${CFG_PATH}"
fi

fetch_file "incus-bw-limiter.service" "${SERVICE_PATH}"
chmod 0644 "${SERVICE_PATH}"

# Verify built-in deterministic self-tests before starting daemon
"${BIN_PATH}" selftest

systemctl daemon-reload
systemctl enable --now incus-bw-limiter.service
systemctl restart incus-bw-limiter.service

sleep 1
systemctl --no-pager --full status incus-bw-limiter.service | head -n 15
echo ""
"${BIN_PATH}" status || true
