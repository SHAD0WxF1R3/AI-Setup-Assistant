#!/usr/bin/env bash
# End-to-end check: service health, a chat completion with timing, and a tool-call test.
source "$(dirname "$0")/lib.sh"
require_user
base="http://127.0.0.1:${PORT}/v1"

log "Service"
systemctl is-active --quiet "$SERVICE_NAME" && ok "$SERVICE_NAME active" || die "$SERVICE_NAME not running (journalctl -u $SERVICE_NAME -e)"

log "Models endpoint"
curl -fsS "$base/models" | jq -r '.data[].id' | sed 's/^/     /'

log "Chat completion"
start=$(date +%s.%N)
resp=$(curl -fsS "$base/chat/completions" -H 'Content-Type: application/json' -d "$(jq -n --arg m "$MODEL_ALIAS" \
  '{model:$m, max_tokens:512, messages:[{role:"user",content:"Reply with exactly: ready"}]}')")
end=$(date +%s.%N)
echo "     reply : $(jq -r '.choices[0].message.content' <<<"$resp" | tr '\n' ' ')"
elapsed=$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", e - s }')
echo "     tokens: $(jq -r '.usage.completion_tokens' <<<"$resp") completion in ${elapsed}s (includes prompt processing)"

log "Tool calling (what Hermes depends on)"
tool_resp=$(curl -fsS "$base/chat/completions" -H 'Content-Type: application/json' -d "$(jq -n --arg m "$MODEL_ALIAS" '{
  model:$m, max_tokens:1024,
  messages:[{role:"user",content:"What is the weather in Paris? Use the tool."}],
  tools:[{type:"function",function:{name:"get_weather",description:"Get weather for a city",
    parameters:{type:"object",properties:{city:{type:"string"}},required:["city"]}}}]
}')")
if jq -e '.choices[0].message.tool_calls[0].function.name == "get_weather"' <<<"$tool_resp" >/dev/null; then
  ok "Model returned a structured tool call"
else
  warn "No structured tool call returned. Hermes will struggle. Check --jinja and that the model supports tools."
  jq -r '.choices[0].message' <<<"$tool_resp" | head -n 10
fi

log "GPU"
if have nvtop; then echo "     run 'nvtop' or 'radeontop' in another terminal during a request to watch load"; fi
sensors 2>/dev/null | grep -iA6 amdgpu | head -n 8 || true

have hermes && { log "Hermes"; hermes config show 2>/dev/null | grep -iE 'model|base_url|provider' | head -n 6 || true; }
