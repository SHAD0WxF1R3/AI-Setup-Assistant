#!/usr/bin/env bash
# Installs Hermes Agent (Nous Research) and points it at the local llama-server.
source "$(dirname "$0")/lib.sh"
require_user

# Hermes' installer lists models from the endpoint, so the server must already be running.
curl -fsS "http://127.0.0.1:${PORT}/v1/models" >/dev/null 2>&1 \
  || die "No server on port ${PORT}. Run ./30-install-service.sh first."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
installer="$work/hermes-install.sh"

log "Downloading the Hermes installer (saved first so you can read it)"
curl -fsSL https://hermes-agent.nousresearch.com/install.sh -o "$installer"
echo "     sha256: $(sha256sum "$installer" | cut -d' ' -f1)"
echo "     lines : $(wc -l <"$installer")"

if [[ "${HERMES_REVIEW:-0}" == "1" ]]; then
  ${PAGER:-less} "$installer"
  read -r -p "Run it? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || die "Aborted."
fi

log "Running the installer"
echo "     If it asks for a provider: choose 'Custom endpoint', URL http://127.0.0.1:${PORT}/v1,"
echo "     leave the API key blank, pick model '${MODEL_ALIAS}', context length ${HERMES_CTX}."
bash "$installer"

export PATH="$HOME/.local/bin:$PATH"
have hermes || die "'hermes' not on PATH after install. Open a new shell and run: hermes --version"

# config.yaml is the single source of truth for model + endpoint in Hermes.
log "Writing model settings to ~/.hermes/config.yaml"
set_cfg() { hermes config set "$1" "$2" >/dev/null 2>&1 && ok "$1 = $2" || warn "could not set $1 (set it with 'hermes model' instead)"; }
set_cfg model.provider custom
set_cfg model.default "$MODEL_ALIAS"
set_cfg model.base_url "http://127.0.0.1:${PORT}/v1"
set_cfg model.context_length "$HERMES_CTX"

cat <<EOF

Hermes is installed. Try it:
    hermes                      # terminal UI
    hermes config show          # confirm provider=custom and the base_url
Messaging (Telegram/Discord/Slack/...):
    hermes gateway setup
EOF
