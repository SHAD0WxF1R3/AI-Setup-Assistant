#!/usr/bin/env bash
# Finds out why Hermes "cannot reach out" and how heavy its tool prompt is for a 14B model.
#   ./96-agent-diagnose.sh            read-only checks plus three short Hermes one-shots (web, terminal, prompt size)
#   ./96-agent-diagnose.sh sampling   give llama-server Qwen3's recommended sampling defaults and restart it
#   ./96-agent-diagnose.sh timeouts   raise Hermes' wait-for-model limits (for "No reply: local didn't produce a reply") and restart the gateway
#   ./96-agent-diagnose.sh timeouts-log   show what the gateway log says happened to the last failed turn
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"
LOCAL="$ROOT_DIR/config.local.env"
ENV_FILE="$HOME/.hermes/.env"
base="http://127.0.0.1:${PORT}"
FAILS=0
bad() { warn "$*"; FAILS=$((FAILS + 1)); }

if [[ "${1:-}" == sampling ]]; then
  if [[ "$EXTRA_ARGS" == *--temp* ]]; then ok "sampling flags already present in EXTRA_ARGS"; exit 0; fi
  new="$EXTRA_ARGS --temp 0.6 --top-p 0.95 --top-k 20 --min-p 0"
  tmp="$(mktemp)"; touch "$LOCAL"; grep -v '^EXTRA_ARGS=' "$LOCAL" >"$tmp" || true
  printf 'EXTRA_ARGS="%s"\n' "$new" >>"$tmp"; cat "$tmp" >"$LOCAL"; rm -f "$tmp"
  ok "EXTRA_ARGS is now: $new"
  echo "     (server-side defaults; a client that sends its own temperature overrides them)"
  exec "$ROOT_DIR/30-install-service.sh"
fi

if [[ "${1:-}" == timeouts ]]; then
  have hermes || die "hermes not found on PATH"
  T="${HERMES_WAIT_SECONDS:-3600}"     # how long Hermes waits on the model before giving up (config.local.env can set HERMES_WAIT_SECONDS)
  log "Raising Hermes' wait limits to ${T}s and retries to 5"
  mkdir -p "$HOME/.hermes"; touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
  envset() { local tmp; tmp="$(mktemp)"; grep -v "^$1=" "$ENV_FILE" >"$tmp" || true; printf '%s=%s\n' "$1" "$2" >>"$tmp"; cat "$tmp" >"$ENV_FILE"; rm -f "$tmp"; ok "$1=$2"; }
  envset HERMES_API_TIMEOUT "$T"                  # whole-request limit (default 1800)
  envset HERMES_LOCAL_STREAM_STALE_TIMEOUT "$T"   # silence limit for local servers while the model thinks (default 900)
  envset HERMES_API_CALL_STALE_TIMEOUT "$T"       # non-streaming stale detector (default 90)
  envset HERMES_STREAM_STALE_GIVEUP 0             # never trip the "unresponsive after N stale attempts" breaker
  cs() { timeout 30 hermes config set "$1" "$2" </dev/null >/dev/null 2>&1 && ok "$1 = $2" || warn "could not set $1 (your Hermes version may not have it; the env vars above still apply)"; }
  cs agent.local_stream_stale_timeout "$T"
  cs agent.api_max_retries 5
  cs providers.custom.request_timeout_seconds "$T"
  cs providers.custom.stale_timeout_seconds "$T"
  if systemctl --user is-active --quiet hermes-gateway 2>/dev/null; then restart_gateway; else echo "     (no running gateway; new 'hermes' sessions pick this up)"; fi
  echo
  echo "     If it still says 'No reply', run: ./96-agent-diagnose.sh timeouts-log"
  echo "     A reply can also be empty because the model spent its whole output budget thinking, not because of a timeout."
  exit 0
fi

if [[ "${1:-}" == timeouts-log ]]; then
  log "Recent timeout / empty-reply lines (gateway journal and ~/.hermes/logs)"
  { journalctl --user -u hermes-gateway --since "-3h" --no-pager 2>/dev/null
    tail -n 400 "$HOME"/.hermes/logs/*.log 2>/dev/null; } \
    | grep -i -E "stale|timed? ?out|unresponsive|truncat|finish_reason|empty|no reply|retry" | tail -n 25 | sed 's/^/     /' || true
  echo
  echo "     stale / timed out        -> run: ./96-agent-diagnose.sh timeouts"
  echo "     truncated / length       -> the model ran out of output tokens while thinking: ./97-toolcall-debug.sh fix-nothink"
  echo "     nothing matches          -> the server may have been busy with another slot; check: curl -s http://127.0.0.1:${PORT}/slots"
  exit 0
fi

have hermes || die "hermes not found on PATH"

log "1. llama-server"
curl -fsS -m 5 "$base/health" >/dev/null 2>&1 || die "llama-server is not answering on $PORT (journalctl -u $SERVICE_NAME -e)"
id="$(curl -fsS "$base/v1/models" | jq -r '.data[0].id')"; echo "     model id: $id"
nctx="$(curl -fsS "$base/props" 2>/dev/null | jq -r '.default_generation_settings.n_ctx // empty' 2>/dev/null || true)"
if [[ "$nctx" =~ ^[0-9]+$ ]]; then
  echo "     context actually allocated: $nctx (configured $CTX_SIZE, slots ${SLOTS:-1})"
  ((nctx >= HERMES_CTX)) || bad "Context is below 64K, which Hermes needs for its tool prompt plus history. The server may have clamped it to the model's training length."
else echo "     (could not read /props)"; fi
unit="$(systemctl cat "$SERVICE_NAME" 2>/dev/null || true)"
grep -q -- '--jinja' <<<"$unit" && ok "--jinja is on" || bad "--jinja missing from the service: tool calls cannot work"
kv="$(grep -oE -- '--cache-type-k [a-z0-9_]+' <<<"$unit" | awk '{print $2}')"
echo "     KV cache: ${kv:-?}"; [[ "$kv" == q4_0 ]] && bad "KV cache is q4_0, which hurts tool-call formatting. Prefer q8_0 (./35-switch-model.sh qwen3-14b --kv q8_0 --ctx 49152, or gpt-oss-20b)."

log "2. Hermes configuration"
hermes --version 2>&1 | head -n1 | sed 's/^/     /'
cfg="$(timeout 30 hermes config show </dev/null 2>&1 || true)"
grep -iE 'provider|base_url|default|backend|toolsets|max_turns|context' <<<"$cfg" | head -n 14 | sed 's/^/     /'
grep -q "127.0.0.1:${PORT}\|localhost:${PORT}" <<<"$cfg" || bad "Hermes' model.base_url does not point at port ${PORT}. Fix: hermes config set model.base_url http://127.0.0.1:${PORT}/v1"
ap="$(grep -iE 'approvals|unattended_mode|single_query_mode|cron_mode|yolo' <<<"$cfg" | head -n 6 || true)"
echo "     approvals: ${ap:-not shown by 'hermes config show' (defaults: mode smart, single_query_mode deny, unattended_mode deny)}"
echo "     (a command Hermes flags as dangerous is DENIED, not asked, in one-shot (-q/-z) runs and via the API server / Open WebUI)"
echo "     hermes doctor:"; timeout 120 hermes doctor </dev/null 2>&1 | tail -n 15 | sed 's/^/       /' || true

log "3. Web backend and the local stack"
envkeys="$(grep -oE '^(FIRECRAWL_API_URL|FIRECRAWL_API_KEY|SEARXNG_URL|TAVILY_API_KEY|BRAVE_SEARCH_API_KEY)=' "$ENV_FILE" 2>/dev/null | tr -d '=' | tr '\n' ' ' || true)"
echo "     web variables in ~/.hermes/.env: ${envkeys:-none}"
[[ -n "$envkeys" ]] || bad "No web backend is configured, so web_search has nothing to call. Run ./70-selfhost-web.sh (it writes these only after the stack builds)."
if curl -fsS -m 5 "http://127.0.0.1:${FIRECRAWL_PORT:-3002}/health/readiness" >/dev/null 2>&1; then ok "Firecrawl answers"; else bad "Firecrawl is not answering on ${FIRECRAWL_PORT:-3002}: page extraction will fail. ./70-selfhost-web.sh status"; fi
sx="$(curl -fsS -m 20 "http://127.0.0.1:${SEARXNG_PORT:-8888}/search?q=test&format=json" 2>/dev/null | jq -r '.results|length' 2>/dev/null || echo 0)"
[[ "$sx" =~ ^[0-9]+$ ]] && ((sx > 0)) && ok "SearXNG returns results ($sx)" || bad "SearXNG gave no JSON results: search will fail (403 = json format off in its settings.yml)."

log "4. What Hermes sends to the model"
ts="$(date '+%Y-%m-%d %H:%M:%S')"
timeout 300 hermes -z "Reply with the single word OK." </dev/null >/dev/null 2>&1 || true
jl="$(journalctl -u "$SERVICE_NAME" --since "$ts" --no-pager 2>/dev/null || sudo journalctl -u "$SERVICE_NAME" --since "$ts" --no-pager 2>/dev/null || true)"
ptok="$(awk '/prompt eval time/ { for (i = 1; i <= NF; i++) if ($i == "/" && $(i+2) ~ /^tokens/) n = $(i+1) } END { print n }' <<<"$jl")"
if [[ "$ptok" =~ ^[0-9]+$ ]]; then
  echo "     first request carried about $ptok prompt tokens (system prompt + tool schemas)"
  if ((ptok > 12000)); then bad "That is a heavy tool prompt for a 14B model. Turn off toolsets you do not use: 'hermes tools', or /tools list and /tools disable <name> inside Hermes."
  else ok "Prompt size is reasonable"; fi
else echo "     (could not read the prompt size from the server log)"; fi

log "5. Can Hermes actually use its tools?"
out="$(timeout 300 hermes -z "Use the terminal tool to run: echo hermes-terminal-ok . Reply with only the command's output." </dev/null 2>&1 || true)"
if grep -q 'hermes-terminal-ok' <<<"$out"; then ok "terminal tool works"; else bad "terminal tool did not run. Reply was: $(tail -n 3 <<<"$out" | tr '\n' ' ' | cut -c1-200)"; fi
out="$(timeout 300 hermes -z "Use the web_search tool to search for: llama.cpp github . Reply with only the URL of the first result." </dev/null 2>&1 || true)"
if grep -qE 'https?://' <<<"$out"; then ok "web_search works: $(grep -oE 'https?://[^ )]+' <<<"$out" | head -n1)"; else bad "web_search did not return a URL. Reply was: $(tail -n 3 <<<"$out" | tr '\n' ' ' | cut -c1-200)"; fi

echo
if ((FAILS == 0)); then ok "No problems found."; else
  warn "$FAILS problem(s) above. If both tool tests failed while the backend checks passed, run ./97-toolcall-debug.sh: the server is probably not turning the model's tool calls into structured ones."
fi
