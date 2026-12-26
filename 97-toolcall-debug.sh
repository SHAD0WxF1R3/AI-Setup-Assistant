#!/usr/bin/env bash
# Finds out why tool calls come back as text like <tool_call>{...}</tool_call> and loop.
#   ./97-toolcall-debug.sh              run the checks (3 tries each, thinking on and off)
#   ./97-toolcall-debug.sh fix-nothink  turn Qwen3 thinking off in the chat template and restart the server
#   ./97-toolcall-debug.sh fix-undo     remove that setting again
source "$(dirname "$0")/lib.sh"
require_user
base="http://127.0.0.1:${PORT}/v1"
LOCAL="$ROOT_DIR/config.local.env"
TRIES="${TRIES:-3}"

upsert_raw() { # upsert_raw KEY 'RAW-ASSIGNMENT-VALUE' (single-quoted so JSON braces/quotes survive sourcing)
  local tmp; tmp="$(mktemp)"; touch "$LOCAL"
  grep -v "^$1=" "$LOCAL" >"$tmp" || true
  printf "%s='%s'\n" "$1" "$2" >>"$tmp"; cat "$tmp" >"$LOCAL"; rm -f "$tmp"
}

case "${1:-check}" in
  fix-nothink)
    upsert_raw CHAT_TEMPLATE_KWARGS '{"enable_thinking":false}'
    "$ROOT_DIR/30-install-service.sh"; exit $? ;;
  fix-undo)
    upsert_raw CHAT_TEMPLATE_KWARGS ''
    "$ROOT_DIR/30-install-service.sh"; exit $? ;;
  check) ;;
  *) sed -n '2,5p' "$0"; exit 1 ;;
esac

curl -fsS -m 5 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 || die "llama-server is not answering on port ${PORT} (journalctl -u $SERVICE_NAME -e)"

log "What is running"
cmd="$(systemctl show -p ExecStart --value "$SERVICE_NAME" 2>/dev/null | tr ';' '\n' | grep -E 'argv\[\]=' | head -n1 || true)"
for k in ' -m ' '--cache-type-k' ' -c ' '--jinja' '--chat-template-kwargs' '--rope-scaling' '--reasoning'; do
  v="$(grep -oE -- "${k}[ =]+[^ ]+" <<<"$cmd" | head -n1 || true)"; [[ -n "$v" ]] && echo "     $v"
done
echo "     $("$LLAMA_BIN" --version 2>&1 | head -n1 || true)"
echo "     served model id: $(curl -fsS "$base/models" | jq -r '.data[0].id')"

body() { # body <enable_thinking: default|off>
  jq -n --arg m "$MODEL_ALIAS" --arg mode "$1" '{
    model:$m, max_tokens:2500, temperature:0.6,
    messages:[{role:"system",content:"You are an assistant with web tools. Use them when asked."},
              {role:"user",content:"Search the web for: top 90s songs by ratings and popular criticisms. Use the web_search tool."}],
    tools:[{type:"function",function:{name:"web_search",description:"Search the web and return result links",
      parameters:{type:"object",properties:{query:{type:"string"},limit:{type:"integer",description:"results to return, max 100"}},required:["query"]}}}]
  } + (if $mode=="off" then {chat_template_kwargs:{enable_thinking:false}} else {} end)'
}

run_variant() { # run_variant <default|off>  -> sets PARSED, LEAKED, ENDLESS
  local i r parsed=0 leaked=0 endless=0 fin toks
  for ((i = 1; i <= TRIES; i++)); do
    r="$(curl -sS -m 300 "$base/chat/completions" -H 'Content-Type: application/json' -d "$(body "$1")" || true)"
    if jq -e '.choices[0].message.tool_calls[0].function.name == "web_search"' <<<"$r" >/dev/null 2>&1; then parsed=$((parsed + 1)); fi
    if jq -e '[.choices[0].message.content, .choices[0].message.reasoning_content] | map(. // "") | join(" ") | test("<tool_call>")' <<<"$r" >/dev/null 2>&1; then leaked=$((leaked + 1)); fi
    fin="$(jq -r '.choices[0].finish_reason // "?"' <<<"$r" 2>/dev/null || echo '?')"; toks="$(jq -r '.usage.completion_tokens // "?"' <<<"$r" 2>/dev/null || echo '?')"
    [[ "$fin" == length ]] && endless=$((endless + 1))
    echo "     try $i: finish=$fin tokens=$toks tool_call_parsed=$(jq -e '.choices[0].message.tool_calls|length>0' <<<"$r" >/dev/null 2>&1 && echo yes || echo no)"
    LAST="$r"
  done
  PARSED=$parsed; LEAKED=$leaked; ENDLESS=$endless
}

log "Thinking ON (the default, what Hermes sends)"; run_variant default; P1=$PARSED; L1=$LEAKED; E1=$ENDLESS; LAST1="$LAST"
log "Thinking OFF"; run_variant off; P2=$PARSED; L2=$LEAKED; E2=$ENDLESS

echo; log "Reading the result"
echo "     thinking on : parsed ${P1}/${TRIES}, text leaked ${L1}, ran out of tokens ${E1}"
echo "     thinking off: parsed ${P2}/${TRIES}, text leaked ${L2}, ran out of tokens ${E2}"
if ((P1 == TRIES)); then
  ok "The server returns proper tool calls. The loop is on the Hermes side (history, context, or tool settings), not llama-server."
  echo "     Look at the end of Hermes' log, and start a fresh session (the history may be polluted by earlier looping turns; /new inside Hermes if your version has it)."
elif ((P2 == TRIES)); then
  warn "Tool calls only parse with thinking off: the model writes the call inside its <think> block, where llama-server does not look."
  echo "     Fix: ./97-toolcall-debug.sh fix-nothink     (undo: ./97-toolcall-debug.sh fix-undo)"
  echo "     Cost: Qwen3 loses its step-by-step thinking. gpt-oss-20b uses a different tool-call format, which may avoid it (untested here): ./35-switch-model.sh gpt-oss-20b"
elif ((P1 == 0 && P2 == 0)); then
  warn "Neither mode produces a parsed tool call."
  if grep -q 'cache-type-k[ =]+q4_0' <<<"$cmd"; then echo "     The KV cache is q4_0, which degrades tool formatting. Try: ./35-switch-model.sh qwen3-14b --kv q8_0 --ctx 49152, or use gpt-oss-20b / qwen3-8b."; fi
  echo "     Also check: the build is recent (./80-update.sh), the model is an instruct build with a tool template, and --jinja is in the flags above."
  echo "     Raw reply of the last thinking-on try:"; jq -r '.choices[0].message | {content, reasoning_content, tool_calls} | tostring' <<<"$LAST1" 2>/dev/null | cut -c1-600 | sed 's/^/       /'
else
  warn "Unreliable: some tries parse and some do not. This is typical of a heavily quantised KV cache or of sampling that is too hot."
  echo "     Try thinking off (fix-nothink), a q8_0 KV cache, or ./35-switch-model.sh gpt-oss-20b."
fi
