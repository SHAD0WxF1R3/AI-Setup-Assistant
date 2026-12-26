#!/usr/bin/env bash
# shellcheck shell=bash
# Shared helpers. Source this from every script.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.env
source "$ROOT_DIR/config.env"
if [[ -f "$ROOT_DIR/config.local.env" ]]; then
  # shellcheck disable=SC1091
  source "$ROOT_DIR/config.local.env"
fi

# MI25 = Vega 10 (PCI 1002:6860-687f), ISA gfx900. Detection lives in 00-preflight.sh.
MI25_PCI_ID="1002:686"   # prefix: Vega 10 IDs (MI25, WX 9100, Vega FE share the 686x range)
GFX_TARGET="gfx900"
LLAMA_DIR="$SRC_DIR/llama.cpp"
LLAMA_BIN="$LLAMA_DIR/build/bin/llama-server"
MODEL_PATH="$MODEL_DIR/${MODEL_SUBDIR:+$MODEL_SUBDIR/}$MODEL_FILE"   # MODEL_SUBDIR: local-only folder (set by 35 for repo-root files)
SERVICE_NAME="mi25-llama"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ok\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33mwarn\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mfail\033[0m  %s\n' "$*" >&2; exit 1; }

require_user() {
  [[ $EUID -ne 0 ]] || die "Run as your normal user; sudo is called where needed."
  # Files extracted with sudo (or copied by root) stay root-owned and the scripts then cannot save their settings.
  local d="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[1]:-$0}")" && pwd)}" f
  for f in "$d" "$d/config.local.env" "$d/config.local.env.premodel"; do
    if [[ -e "$f" && ! -w "$f" ]]; then
      die "Cannot write to $f (owned by $(stat -c %U "$f")). Fix once with:  sudo chown -R \"\$USER\": \"$d\"   (and unpack with plain 'tar xzf', not sudo)"
    fi
  done
}
require_arch() { command -v pacman >/dev/null 2>&1 || die "pacman not found: this needs an Arch-based distro."; }
have()         { command -v "$1" >/dev/null 2>&1; }

# Wait until llama-server answers /health (model loading can take a while).
wait_for_server() {
  local tries="${1:-180}" i
  for ((i = 0; i < tries; i++)); do
    if curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}
