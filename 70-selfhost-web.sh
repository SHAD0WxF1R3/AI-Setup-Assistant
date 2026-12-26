#!/usr/bin/env bash
# Self-hosted web tools for Hermes, all in Docker and bound to localhost:
#   Firecrawl (extract / crawl, pinned release)  -> http://127.0.0.1:3002
#   SearXNG   (search, JSON API enabled)         -> http://127.0.0.1:8888
# and points Hermes at them, with a high agent.max_turns.
#
#   ./70-selfhost-web.sh [install]   build/start the stack, configure Hermes
#   ./70-selfhost-web.sh test        health + functional checks (scrape, SearXNG, Firecrawl search)
#   ./70-selfhost-web.sh status      containers, ports, Hermes settings
#   ./70-selfhost-web.sh update    pull SearXNG, rebuild at FIRECRAWL_REF, re-test (80-update.sh calls this)
#   ./70-selfhost-web.sh down        stop the stack (data volumes are kept)
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"

FC_DIR="$WEB_STACK_DIR/firecrawl"
SX_DIR="$WEB_STACK_DIR/searxng"
OVERRIDE="$WEB_STACK_DIR/override.yaml"
HERMES_HOME="$HOME/.hermes"
ENV_FILE="$HERMES_HOME/.env"
FC_URL="http://127.0.0.1:${FIRECRAWL_PORT}"
SX_URL="http://127.0.0.1:${SEARXNG_PORT}"
GATEWAY_RESTART_TIMEOUT="${GATEWAY_RESTART_TIMEOUT:-90}"

# One compose project made of Firecrawl's own docker-compose.yaml plus our override (SearXNG, loopback ports).
dc() { sudo docker compose -p firecrawl --project-directory "$FC_DIR" -f "$FC_DIR/docker-compose.yaml" -f "$OVERRIDE" "$@"; }

env_set() { # upsert KEY=VALUE in ~/.hermes/.env without putting values on a command line
  local key="$1" val="$2" tmp
  mkdir -p "$HERMES_HOME"; touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
  tmp="$(mktemp)"; chmod 600 "$tmp"
  grep -v "^${key}=" "$ENV_FILE" >"$tmp" || true
  printf '%s=%s\n' "$key" "$val" >>"$tmp"
  cat "$tmp" >"$ENV_FILE"; rm -f "$tmp"
}

set_cfg() { # set_cfg <dotted.key> <value>   -> ~/.hermes/config.yaml via the hermes CLI
  if timeout 30 hermes config set "$1" "$2" </dev/null >/dev/null 2>&1; then ok "$1 = $2"; else
    warn "could not set $1. Add it to ~/.hermes/config.yaml by hand (see the end of this output)."
    CFG_FAILED=1
  fi
}
CFG_FAILED=0

restart_gateway() { # visible and time-limited: 'restart' drains in-flight agent turns first
  log "Restarting the Hermes gateway so it reads the new settings (waits up to ${GATEWAY_RESTART_TIMEOUT}s)"
  if timeout "$GATEWAY_RESTART_TIMEOUT" hermes gateway restart </dev/null; then return 0; fi
  warn "restart did not complete; trying systemd directly"
  timeout 30 systemctl --user restart hermes-gateway </dev/null || warn "restart manually: hermes gateway restart"
}

ensure_docker() {
  if ! have docker || ! sudo docker compose version >/dev/null 2>&1; then
    log "Installing Docker + compose plugin"
    sudo pacman -S --needed --noconfirm docker docker-compose docker-buildx
  fi
  sudo systemctl enable --now docker
  local v major minor
  v="$(sudo docker compose version --short 2>/dev/null | sed 's/^v//')"
  major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]] || ((major < 2 || (major == 2 && minor < 24))); then
    die "Docker Compose ${v:-unknown} is too old (need 2.24+ for the loopback-only port override). sudo pacman -Syu docker-compose"
  fi
  ok "Docker Compose ${v}"
}

resolve_ref() { # FIRECRAWL_REF=auto -> earliest release tag containing FIRECRAWL_FIX_COMMIT, else that commit
  [[ "$FIRECRAWL_REF" == auto ]] || { echo "$FIRECRAWL_REF"; return; }
  git -C "$FC_DIR" cat-file -e "${FIRECRAWL_FIX_COMMIT}^{commit}" 2>/dev/null \
    || die "commit $FIRECRAWL_FIX_COMMIT not found in the Firecrawl checkout; set FIRECRAWL_REF to a tag or 'main' in config.local.env"
  local tags t
  tags="$(git -C "$FC_DIR" tag --contains "$FIRECRAWL_FIX_COMMIT" || true)"
  t="$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | sort -V | sed -n 1p || true)"
  echo "${t:-$FIRECRAWL_FIX_COMMIT}"
}

write_files() {
  mkdir -p "$WEB_STACK_DIR" "$SX_DIR"

  # --- Firecrawl checkout, pinned ---
  if [[ -d "$FC_DIR/.git" ]]; then
    git -C "$FC_DIR" fetch --tags --quiet origin
  else
    log "Cloning Firecrawl"
    git clone --quiet https://github.com/firecrawl/firecrawl.git "$FC_DIR"
  fi
  local ref; ref="$(resolve_ref)"
  git -C "$FC_DIR" -c advice.detachedHead=false checkout --quiet "$ref"
  ok "Firecrawl at $ref ($(git -C "$FC_DIR" rev-parse --short HEAD))"

  # --- Firecrawl .env: exactly the four variables its guide specifies. The DB password is generated once
  # and kept: changing it later would lock Firecrawl out of its existing Postgres volume.
  if [[ -f "$FC_DIR/.env" ]]; then
    ok "Keeping existing $FC_DIR/.env"
  else
    ( umask 077
      cat >"$FC_DIR/.env" <<EOF
USE_DB_AUTHENTICATION=false
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_DB=postgres
EOF
    )
    ok "Wrote $FC_DIR/.env (mode 600, generated DB password)"
  fi

  # --- SearXNG settings: JSON output must be on or it answers 403; limiter off for a private instance ---
  if [[ ! -f "$SX_DIR/settings.yml" ]]; then
    cat >"$SX_DIR/settings.yml" <<EOF
use_default_settings: true
server:
  secret_key: "$(openssl rand -hex 32)"
  limiter: false
  image_proxy: false
search:
  formats:
    - html
    - json
EOF
    chmod 644 "$SX_DIR/settings.yml"
    ok "Wrote $SX_DIR/settings.yml (json enabled)"
  elif ! grep -q 'json' "$SX_DIR/settings.yml"; then
    warn "$SX_DIR/settings.yml has no 'json' format: SearXNG will answer 403 to the API. Add it under search.formats."
  fi

  # --- Compose override: loopback-only ports (Docker publishes on 0.0.0.0 otherwise, and bypasses ufw),
  # SearXNG in the same project, worker limits raised, Firecrawl /search pointed at SearXNG. ---
  cat >"$OVERRIDE" <<EOF
services:
  api:
    ports: !override
      - "127.0.0.1:${FIRECRAWL_PORT}:3002"
    environment:
      SEARXNG_ENDPOINT: http://searxng:8080
      MAX_CPU: "${WORKER_MAX_CPU}"
      MAX_RAM: "${WORKER_MAX_RAM}"
  searxng:
    image: searxng/searxng:latest
    restart: unless-stopped
    ports:
      - "127.0.0.1:${SEARXNG_PORT}:8080"
    volumes:
      - ${SX_DIR}:/etc/searxng
    environment:
      SEARXNG_BASE_URL: http://localhost:${SEARXNG_PORT}/
EOF
  ok "Wrote $OVERRIDE"
}

wait_ready() {
  log "Waiting for Firecrawl (${FC_URL}/health/readiness)"
  local i
  for i in $(seq 1 90); do
    if curl -fsS -m 5 "${FC_URL}/health/readiness" >/dev/null 2>&1; then ok "Firecrawl is ready"; return 0; fi
    sleep 4
  done
  warn "Firecrawl did not become ready in 6 minutes. See: sudo docker compose -p firecrawl logs --tail 50 api"
  return 1
}

do_test() {
  local fail=0 r n
  log "Firecrawl readiness"
  curl -fsS -m 5 "${FC_URL}/health/readiness" >/dev/null && ok "ready" || { warn "not ready"; fail=1; }

  log "Firecrawl scrape (example.com)"
  r="$(curl -sS -m 80 -X POST "${FC_URL}/v2/scrape" -H 'Content-Type: application/json' \
        -d '{"url":"https://example.com","formats":["markdown"],"timeout":60000}' || true)"
  if jq -e '.success == true and (.data.markdown | length > 0)' <<<"$r" >/dev/null 2>&1; then ok "scrape returned markdown"; else
    warn "scrape failed: $(head -c 300 <<<"$r")"; fail=1; fi

  log "SearXNG JSON search"
  r="$(curl -sS -m 30 "${SX_URL}/search?q=firecrawl&format=json" || true)"
  n="$(jq -r '.results | length' <<<"$r" 2>/dev/null || echo 0)"
  if [[ "$n" =~ ^[0-9]+$ ]] && ((n > 0)); then ok "SearXNG returned ${n} results"; else
    warn "SearXNG returned no results (403 = json format missing in settings.yml; empty = engines blocked): $(head -c 200 <<<"$r")"; fail=1; fi

  log "Firecrawl /search (via SearXNG)"
  r="$(curl -sS -m 60 -X POST "${FC_URL}/v2/search" -H 'Content-Type: application/json' -d '{"query":"firecrawl","limit":3}' || true)"
  if jq -e '.success == true' <<<"$r" >/dev/null 2>&1; then ok "Firecrawl search works"; else
    warn "Firecrawl /search failed (Hermes can still use SearXNG directly): $(head -c 200 <<<"$r")"; fi

  return "$fail"
}

configure_hermes() {
  if ! have hermes; then warn "hermes not found; skipping Hermes configuration"; return 0; fi
  log "Pointing Hermes at the local stack"
  env_set FIRECRAWL_API_URL "$FC_URL"
  env_set FIRECRAWL_API_KEY "local-selfhost"   # ignored by the server; some Hermes versions refuse to use the URL without a key
  env_set SEARXNG_URL "$SX_URL"
  ok "Wrote FIRECRAWL_API_URL / FIRECRAWL_API_KEY / SEARXNG_URL to $ENV_FILE"
  set_cfg web.search_backend "$WEB_SEARCH_BACKEND"
  set_cfg web.extract_backend firecrawl
  set_cfg agent.max_turns "$WEB_MAX_TURNS"

  if systemctl --user is-active --quiet hermes-gateway 2>/dev/null; then
    restart_gateway
  else
    echo "     (no running gateway service; new 'hermes' sessions pick the settings up)"
  fi
  if ((CFG_FAILED)); then
    cat <<EOF

Add this to ~/.hermes/config.yaml by hand:
    web:
      search_backend: "${WEB_SEARCH_BACKEND}"
      extract_backend: "firecrawl"
    agent:
      max_turns: ${WEB_MAX_TURNS}
EOF
  fi
}

do_install() {
  local free_gb
  free_gb=$(df -BG --output=avail "$HOME" | tail -n1 | tr -dc '0-9')
  ((free_gb >= 10)) || warn "Only ${free_gb} GB free in \$HOME; the Firecrawl images are large."
  ensure_docker
  write_files
  log "Building and starting the stack (first build takes several minutes)"
  dc up --build -d
  wait_ready || true
  do_test || warn "Some checks failed: see above. Re-run './70-selfhost-web.sh test' once containers settle."
  configure_hermes
  cat <<EOF

Done.
  Firecrawl: ${FC_URL}      SearXNG: ${SX_URL}     (both localhost-only, no API key needed)
  Hermes:    web_search -> ${WEB_SEARCH_BACKEND}, web_extract -> firecrawl, agent.max_turns = ${WEB_MAX_TURNS}
Smoke test:  hermes chat --toolsets web -q 'Use web_search for "bloom filter" with limit 3 and list titles and URLs.'
EOF
}

do_status() {
  echo "Containers:"; dc ps 2>/dev/null | sed 's/^/  /' || echo "  (stack not created yet)"
  echo "Listening:"
  ss -ltnH 2>/dev/null | awk -v a=":${FIRECRAWL_PORT}" -v b=":${SEARXNG_PORT}" '$4 ~ a"$" || $4 ~ b"$" {print "  " $4}'
  echo "Hermes:"
  if have hermes; then hermes config show 2>/dev/null | grep -iE 'search_backend|extract_backend|max_turns' | sed 's/^/  /' || true; fi
}

case "${1:-install}" in
  install) do_install ;;
  test)    do_test ;;
  status)  do_status ;;
  update)  # used by 80-update.sh: fresh images, pinned checkout, rebuild, verify
    ensure_docker; write_files; dc pull searxng; dc up --build -d; wait_ready || true; do_test ;;
  down)    dc down ;;
  *) sed -n '2,13p' "$0"; exit 1 ;;
esac
