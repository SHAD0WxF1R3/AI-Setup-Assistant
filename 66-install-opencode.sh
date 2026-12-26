#!/usr/bin/env bash
# Installs OpenCode (terminal coding agent) and points it at the local llama-server, next to Hermes.
#
#   ./66-install-opencode.sh [install]   install OpenCode (if missing) and write its config
#   ./66-install-opencode.sh config      only (re)write the config
#   ./66-install-opencode.sh test        check the server answers and returns a structured tool call
#
# OPENCODE_METHOD=script (default: the official installer, OpenCode 1) | npm | aur (paru/yay, opencode-bin = OpenCode 1)
# OPENCODE_REVIEW=1 opens the installer in $PAGER first. OpenCode 2 is in beta with a different command and config
# format; this script targets the 1.x line that the llama.cpp tutorial configuration is written for.
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"
METHOD="${OPENCODE_METHOD:-script}"
CFG_DIR="$HOME/.config/opencode"
CFG="$CFG_DIR/opencode.json"
BASE="http://127.0.0.1:${PORT}/v1"

do_install() {
  if have opencode; then ok "OpenCode already installed: $(opencode --version 2>&1 | head -n1)"; return 0; fi
  case "$METHOD" in
    script)
      local work installer; work="$(mktemp -d)"; installer="$work/opencode-install.sh"
      trap 'rm -rf "$work"' RETURN
      log "Downloading the OpenCode installer (saved first so you can read it)"
      curl -fsSL https://opencode.ai/install -o "$installer"
      echo "     sha256: $(sha256sum "$installer" | cut -d' ' -f1)"; echo "     lines : $(wc -l <"$installer")"
      if [[ "${OPENCODE_REVIEW:-0}" == 1 ]]; then
        ${PAGER:-less} "$installer"; read -r -p "Run it? [y/N] " yn; [[ "$yn" =~ ^[Yy]$ ]] || die "Aborted."
      fi
      mkdir -p "$HOME/.local/bin"
      OPENCODE_INSTALL_DIR="$HOME/.local/bin" bash "$installer" ;;
    npm)
      have npm || sudo pacman -S --needed --noconfirm nodejs npm
      npm config set prefix "$HOME/.local" >/dev/null 2>&1 || true
      npm install -g opencode-ai ;;
    aur)
      if have paru; then paru -S --needed --noconfirm opencode-bin
      elif have yay; then yay -S --needed --noconfirm opencode-bin
      else die "No AUR helper (paru/yay) found. Use OPENCODE_METHOD=script."; fi ;;
    *) die "OPENCODE_METHOD must be script, npm or aur" ;;
  esac
  hash -r
  have opencode || die "'opencode' is not on PATH after install. Open a new shell, or add ~/.local/bin (or ~/.opencode/bin) to PATH."
  ok "Installed: $(opencode --version 2>&1 | head -n1)"
}

do_config() {
  have jq || sudo pacman -S --needed --noconfirm jq
  mkdir -p "$CFG_DIR"
  local ours; ours="$(jq -n --arg base "$BASE" --arg alias "$MODEL_ALIAS" --argjson ctx "$OPENCODE_CTX" '{
    "$schema": "https://opencode.ai/config.json",
    provider: { llamacpp: {
      npm: "@ai-sdk/openai-compatible", name: "llama.cpp (MI25)",
      options: { baseURL: $base },
      models: { ($alias): { name: "Local model", limit: { context: $ctx, output: 8192 } } } } },
    model: ("llamacpp/" + $alias)
  }')"
  if [[ -s "$CFG" ]]; then
    local bak="$CFG.bak.$(date +%Y%m%d-%H%M%S)"
    if jq -e . "$CFG" >/dev/null 2>&1; then
      cp "$CFG" "$bak"; jq -s '.[0] * .[1]' "$bak" <(printf '%s' "$ours") >"$CFG"
      ok "Merged the llama.cpp provider into $CFG (backup: $bak)"
    else
      warn "$CFG is not plain JSON (comments?), so I left it alone. Add this provider by hand:"; echo "$ours"; return 0
    fi
  else
    printf '%s\n' "$ours" >"$CFG"; ok "Wrote $CFG"
  fi
  echo "     provider llamacpp -> $BASE, model llamacpp/$MODEL_ALIAS, context told to OpenCode: $OPENCODE_CTX"
}

do_test() {
  log "Server"
  curl -fsS -m 5 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1 || die "llama-server is not answering on $PORT (journalctl -u $SERVICE_NAME -e)"
  ok "answering; $(curl -fsS "http://127.0.0.1:${PORT}/slots" 2>/dev/null | jq 'length' 2>/dev/null || echo '?') slot(s) reported"
  log "Tool-call probe (what OpenCode depends on)"
  local r; r="$(curl -fsS -m 300 "$BASE/chat/completions" -H 'Content-Type: application/json' -d "$(jq -n --arg m "$MODEL_ALIAS" '{
    model:$m, max_tokens:1024,
    messages:[{role:"user",content:"Read the file README.md using the tool."}],
    tools:[{type:"function",function:{name:"read",description:"Read a file",parameters:{type:"object",properties:{filePath:{type:"string"}},required:["filePath"]}}}]}')" || true)"
  if jq -e '.choices[0].message.tool_calls[0].function.name == "read"' <<<"$r" >/dev/null 2>&1; then ok "structured tool call returned"
  else warn "no structured tool call. OpenCode will not be able to edit files. Run ./97-toolcall-debug.sh"; fi
  [[ -s "$CFG" ]] && ok "config present: $CFG" || warn "no config yet: ./66-install-opencode.sh config"
  cat <<EOT

Start it in a project:   cd ~/your-project && opencode      (then /models should show llamacpp/${MODEL_ALIAS})
Hermes and OpenCode can now both be connected: the server runs ${SLOTS:-1} slot(s) sharing ${CTX_SIZE} tokens of context.
EOT
}

case "${1:-install}" in
  install) do_install; do_config; do_test ;;
  config)  do_config ;;
  test)    do_test ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
