#!/usr/bin/env bash
# Proves (or disproves) that prompt caching is working, including the host-RAM cache.
# Sequence, with one server slot (-np 1):
#   1. long prefix A + question 1   -> cold: everything is processed
#   2. same prefix A + question 2   -> slot reuse: nearly everything comes from cache
#   3. different prefix B           -> evicts A from the slot (A should move to the RAM cache)
#   4. prefix A again + question 3  -> with --cache-ram this is restored; without it, A is re-processed
# Uses the 'timings' block llama-server adds to responses (prompt_n = tokens processed, cache_n = reused).
source "$(dirname "$0")/lib.sh"
require_user
base="http://127.0.0.1:${PORT}/v1"
LINES="${1:-150}"   # prefix size; ~20 tokens per line. Raise it to stress larger contexts.

curl -fsS "http://127.0.0.1:${PORT}/health" >/dev/null || die "Server not up on port ${PORT}."

mk_prefix() { # mk_prefix <word>
  local i; for ((i = 1; i <= LINES; i++)); do echo "Record $i about ${1}: unit $((i * 7)) logged at station $((i % 13)), status nominal, note ${1}-$i."; done
}
A="$(mk_prefix alpha)"
B="$(mk_prefix bravo)"

ask() { # ask <label> <system> <user>
  local r
  r="$(curl -fsS "$base/chat/completions" -H 'Content-Type: application/json' -d "$(jq -n \
    --arg m "$MODEL_ALIAS" --arg s "$2" --arg u "$3" \
    '{model:$m, max_tokens:4, temperature:0, messages:[{role:"system",content:$s},{role:"user",content:$u}]}')")" \
    || die "request failed ($1)"
  P=$(jq -r '.timings.prompt_n // empty' <<<"$r"); C=$(jq -r '.timings.cache_n // empty' <<<"$r")
  MS=$(jq -r '.timings.prompt_ms // empty' <<<"$r")
  [[ -n "$P" ]] || die "No 'timings' in the response: this llama.cpp build is too old/new to report it. Check journalctl -u $SERVICE_NAME."
  printf '  %-34s processed=%-6s from_cache=%-6s prompt_ms=%s\n' "$1" "$P" "${C:-0}" "${MS%.*}"
}

log "Prompt caching test (prefix ≈ $((LINES * 20)) tokens)"
ask "1 cold: A + Q1"            "$A" "What is record 3 about?";  cold_p=$P
ask "2 slot reuse: A + Q2"      "$A" "What is record 5 about?";  reuse_p=$P
ask "3 evict: B + Q1"           "$B" "What is record 3 about?"
ask "4 restore from RAM: A + Q3" "$A" "What is record 9 about?"; back_p=$P; back_c=${C:-0}

echo
((reuse_p * 10 < cold_p)) && ok "Slot prefix reuse works (step 2 processed ${reuse_p} of ~${cold_p} tokens)" \
  || warn "Step 2 re-processed most of the prompt: prefix caching is not engaging. Check --jinja templates that inject changing text."
if ((back_p * 4 < cold_p)); then
  ok "Host-RAM cache works: step 4 reused ${back_c} tokens after A was evicted (processed only ${back_p})"
else
  warn "Step 4 re-processed A (${back_p} tokens). Check CACHE_RAM_MIB>0, that the service was restarted, and for"
  warn "'forcing full prompt re-processing' in: journalctl -u $SERVICE_NAME | grep -i 'prompt\\|cache'"
fi
