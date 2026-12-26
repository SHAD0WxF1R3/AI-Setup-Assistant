#!/usr/bin/env bash
# Front ends for Hermes Agent.
#   ./60-hermes-frontends.sh discord     # Discord bot via the Hermes messaging gateway
#   ./60-hermes-frontends.sh dashboard   # Hermes web dashboard (has a Chat tab) as a user service, localhost only
#   ./60-hermes-frontends.sh openwebui   # Open WebUI in Docker, talking to Hermes' API server
#   ./60-hermes-frontends.sh status      # what is listening / running
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"
have hermes || die "'hermes' not found. Run ./40-install-hermes.sh first."

HERMES_HOME="$HOME/.hermes"
ENV_FILE="$HERMES_HOME/.env"
WEBUI_PORT="${WEBUI_PORT:-3000}"
API_PORT=8642    # Hermes API server default

# Upsert KEY=VALUE in ~/.hermes/.env without putting secrets on a command line.
env_set() {
  local key="$1" val="$2" tmp
  mkdir -p "$HERMES_HOME"; touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
  tmp="$(mktemp)"; chmod 600 "$tmp"
  grep -v "^${key}=" "$ENV_FILE" >"$tmp" || true
  printf '%s=%s\n' "$key" "$val" >>"$tmp"
  cat "$tmp" >"$ENV_FILE"; rm -f "$tmp"
}

# Every step prints what it is doing and is time-limited with stdin closed, so nothing can wait invisibly
# on a prompt. 'hermes gateway restart' drains in-flight agent turns before swapping processes; that can take a while.
GATEWAY_RESTART_TIMEOUT="${GATEWAY_RESTART_TIMEOUT:-90}"
restart_gateway() {
  log "Enabling linger so the gateway survives logout and starts at boot"
  timeout 20 loginctl enable-linger "$USER" </dev/null || warn "could not enable linger (run: sudo loginctl enable-linger $USER)"
  log "Installing/refreshing the gateway service (hermes gateway install)"
  timeout 60 hermes gateway install </dev/null || warn "gateway install reported a problem (continuing)"
  log "Restarting the gateway; it finishes in-flight agent turns first (waiting up to ${GATEWAY_RESTART_TIMEOUT}s)"
  if timeout "$GATEWAY_RESTART_TIMEOUT" hermes gateway restart </dev/null; then return 0; fi
  warn "restart did not complete; trying 'hermes gateway start'"
  if timeout 30 hermes gateway start </dev/null; then return 0; fi
  warn "trying systemd directly"
  timeout 30 systemctl --user restart hermes-gateway </dev/null \
    || warn "could not (re)start the gateway. Run 'hermes gateway status', or 'hermes gateway' in a terminal to see why."
}

do_discord() {
  cat <<'EOF'
In the Discord Developer Portal (https://discord.com/developers/applications):
  1. New Application -> name it (this is your bot's name; set the avatar under General Information).
  2. Bot tab -> enable  MESSAGE CONTENT INTENT  and  SERVER MEMBERS INTENT  -> Save Changes.
     (Without Message Content Intent the bot stays offline.)
  3. Bot tab -> Reset Token -> copy it now (shown once).
  4. Discord app -> Settings -> Advanced -> Developer Mode on; right-click yourself -> Copy User ID.

EOF
  local token ids appid home
  read -rsp "Bot token (hidden): " token; echo
  [[ -n "$token" ]] || die "No token entered."
  read -rp "Your Discord user ID(s), comma-separated: " ids
  [[ -n "$ids" ]] || die "An allowlist is required, otherwise the bot ignores everyone."
  read -rp "Home channel ID for proactive/cron messages (optional): " home
  read -rp "Application ID, to print the invite link (optional): " appid

  env_set DISCORD_BOT_TOKEN "$token"
  env_set DISCORD_ALLOWED_USERS "$ids"
  [[ -n "$home" ]] && env_set DISCORD_HOME_CHANNEL "$home"
  ok "Saved to $ENV_FILE (mode 600)"

  if [[ -n "$appid" ]]; then
    echo "Invite link (needs Manage Server on the target server):"
    echo "  https://discord.com/oauth2/authorize?client_id=${appid}&scope=bot+applications.commands&permissions=309237763136"
  fi
  restart_gateway
  cat <<'EOF'

Next: invite the bot with the link above, then DM it (it answers every DM) or @mention it in a channel.
Silent bot? Check gateway.log: a "denied by default" warning means the allowlist is missing/wrong.
EOF
}

do_dashboard() {
  local unit_dir="$HOME/.config/systemd/user" hbin
  hbin="$(command -v hermes)"
  mkdir -p "$unit_dir"
  cat >"$unit_dir/hermes-dashboard.service" <<EOF
[Unit]
Description=Hermes web dashboard (localhost only)

[Service]
ExecStart=${hbin} dashboard --no-open
Restart=on-failure

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable --now hermes-dashboard.service
  loginctl enable-linger "$USER" 2>/dev/null || true
  ok "Dashboard on http://127.0.0.1:9119 (Chat tab included)"
  cat <<EOF
It binds to localhost with no login, and it can read/write your .env (API keys). To reach it from
another machine, use an SSH tunnel rather than --host 0.0.0.0:
    ssh -L 9119:127.0.0.1:9119 ${USER}@<this-box>      then open http://localhost:9119
EOF
}

api_ok() { curl -fsS -m 3 "http://127.0.0.1:${API_PORT}/health" >/dev/null 2>&1; }

# Enables Hermes' API server and sets API_KEY. The gateway is only restarted if something actually changed
# (or the API is not answering), so re-running this is cheap and never interrupts a running agent.
ensure_api_server() {
  local cur_key enabled
  cur_key="$(grep '^API_SERVER_KEY=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  enabled="$(grep -c '^API_SERVER_ENABLED=true$' "$ENV_FILE" 2>/dev/null || true)"
  API_KEY="${cur_key:-$(openssl rand -hex 24)}"
  if [[ -n "$cur_key" && "${enabled:-0}" -ge 1 ]] && api_ok; then
    ok "Hermes API server already enabled and answering on :${API_PORT} (gateway left alone)"
    return 0
  fi
  log "Enabling the Hermes API server"
  env_set API_SERVER_ENABLED true
  env_set API_SERVER_KEY "$API_KEY"
  restart_gateway
  log "Waiting for the Hermes API server on :${API_PORT}"
  local _
  for _ in $(seq 1 30); do api_ok && break; sleep 2; done
  api_ok || die "API server not answering on ${API_PORT}. Check: hermes gateway status   (or run 'hermes gateway' in a terminal)."
  ok "Hermes API server is up"
}

# (Re)creates the Open WebUI container. Accounts/chats live in the 'open-webui' volume and survive this.
webui_container() {
  local key
  key="$(grep '^API_SERVER_KEY=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  [[ -n "$key" ]] || die "No API_SERVER_KEY in $ENV_FILE. Run: ./60-hermes-frontends.sh openwebui"
  api_ok || die "Hermes API server is not answering on :${API_PORT}. Run: ./60-hermes-frontends.sh openwebui"

  log "Recreating the open-webui container (bind: ${OPENWEBUI_BIND:-127.0.0.1}, port ${WEBUI_PORT})"
  sudo docker rm -f open-webui >/dev/null 2>&1 || true
  # Host networking so the container can reach an API server bound to 127.0.0.1.
  # PORT moves Open WebUI off 8080 (llama-server uses it); HOST asks it to listen on that address only.
  sudo docker run -d --name open-webui --restart always --network=host \
    -e PORT="$WEBUI_PORT" -e HOST="${OPENWEBUI_BIND:-127.0.0.1}" \
    -e OPENAI_API_BASE_URL="http://127.0.0.1:${API_PORT}/v1" \
    -e OPENAI_API_KEY="$key" \
    -e ENABLE_OLLAMA_API=false \
    -v open-webui:/app/backend/data \
    ghcr.io/open-webui/open-webui:main >/dev/null
  ok "Open WebUI starting (first launch downloads ~150 MB of embedding models; give it a minute)"
}

do_openwebui() {
  if ! have docker; then log "Installing Docker"; sudo pacman -S --needed --noconfirm docker; fi
  log "Making sure Docker is running"
  sudo systemctl enable --now docker
  ensure_api_server
  webui_container

  sleep 5
  local listen
  listen="$(ss -ltnH 2>/dev/null || true)"
  if [[ "${OPENWEBUI_BIND:-127.0.0.1}" == "127.0.0.1" ]] && awk -v p=":${WEBUI_PORT}" '$4 ~ p"$" {print $4}' <<<"$listen" | grep -qvE '^127\.0\.0\.1:'; then
    warn "Open WebUI looks reachable from your LAN. Create the admin account NOW (first signup becomes admin)"
    warn "and/or firewall port ${WEBUI_PORT}."
  fi
  cat <<EOF

Open http://127.0.0.1:${WEBUI_PORT}, create the admin account, and pick the 'hermes-agent' model.
Remote access: ssh -L ${WEBUI_PORT}:127.0.0.1:${WEBUI_PORT} ${USER}@<this-box>
Note: the agent's terminal/file tools run on THIS machine, whoever is chatting.
EOF
}

do_status() {
  echo "Listening:"; ss -ltn 2>/dev/null | grep -E ':(8080|8642|9119|'"${WEBUI_PORT}"')\b' | sed 's/^/  /' || echo "  (none of 8080/8642/9119/${WEBUI_PORT})"
  echo "Services:"
  systemctl is-active "$SERVICE_NAME" 2>/dev/null | sed "s/^/  $SERVICE_NAME: /"
  systemctl --user is-active hermes-dashboard.service 2>/dev/null | sed 's/^/  hermes-dashboard: /' || true
  hermes gateway status 2>/dev/null | sed 's/^/  gateway: /' || true
  have docker && sudo docker ps --filter name=open-webui --format '  open-webui: {{.Status}}' 2>/dev/null || true
}

case "${1:-}" in
  discord)   do_discord ;;
  dashboard) do_dashboard ;;
  openwebui) do_openwebui ;;
  webui-container) webui_container ;;   # internal: used by 61-lan-access.sh (does not touch the gateway)
  status)    do_status ;;
  *) sed -n '2,6p' "$0"; exit 1 ;;
esac
