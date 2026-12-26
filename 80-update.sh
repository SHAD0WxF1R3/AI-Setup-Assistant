#!/usr/bin/env bash
# One place to check for and apply updates to everything this kit installed.
#
#   ./80-update.sh                      check only; changes nothing (docker images are pulled to compare)
#   ./80-update.sh apply [-y]           check, then update whatever is behind (asks first unless -y)
#   ./80-update.sh apply model llama    only the named components
#
# Components: hermes  llama  model  firecrawl  searxng  webui
#   hermes     'hermes update' (pulls code + deps, migrates config, restarts the gateway)
#   llama      git fetch + rebuild llama.cpp; the old binary is restored if the new one fails to serve
#   model      compares the local GGUF's sha256 with the one Hugging Face publishes for the same file
#   firecrawl  newest vX.Y.Z tag; applying bumps FIRECRAWL_REF in config.local.env and rebuilds
#   searxng    docker pull of the image the stack uses
#   webui      docker pull of Open WebUI, container recreated with the same bind address (chats are kept)
# System packages (mesa, vulkan-radeon, docker) are only listed, never changed: upgrade those yourself with
# 'sudo pacman -Syu' so Arch's no-partial-upgrade rule stays in your hands.
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"

MODE=check; ASSUME_YES=0; WANT=()
for a in "$@"; do
  case "$a" in
    check|apply) MODE="$a" ;;
    -y|--yes)    ASSUME_YES=1 ;;
    hermes|llama|model|firecrawl|searxng|webui) WANT+=("$a") ;;
    -h|--help)   sed -n '2,17p' "$0"; exit 0 ;;
    *) die "unknown argument '$a' (try --help)" ;;
  esac
done
((${#WANT[@]})) || WANT=(hermes llama model firecrawl searxng webui)

WEB_DIR="$WEB_STACK_DIR"; FC_DIR="$WEB_DIR/firecrawl"; OVERRIDE="$WEB_DIR/override.yaml"
declare -A STATE NOTE   # STATE: update | current | unknown | skip
set_state() { STATE[$1]="$2"; NOTE[$1]="$3"; }

confirm() {
  ((ASSUME_YES)) && return 0
  [[ -t 0 ]] || { warn "not interactive; re-run with -y to apply"; return 1; }
  local r; read -r -p "$1 [y/N] " r; [[ "$r" =~ ^[Yy]$ ]]
}

upsert_local() { # upsert KEY="VALUE" in config.local.env
  local f="$ROOT_DIR/config.local.env" tmp; tmp="$(mktemp)"
  touch "$f"; grep -v "^$1=" "$f" >"$tmp" || true
  printf '%s="%s"\n' "$1" "$2" >>"$tmp"; cat "$tmp" >"$f"; rm -f "$tmp"
}

compose_container() { # compose_container <service>  -> container id in the firecrawl project
  sudo docker ps -aq --filter label=com.docker.compose.project=firecrawl \
    --filter "label=com.docker.compose.service=$1" 2>/dev/null | head -n1 || true
}

# ---------- checks ----------
check_hermes() {
  if ! have hermes; then set_state hermes skip "not installed"; return; fi
  local v; v="$(timeout 30 hermes --version </dev/null 2>&1 | head -n1 || true)"
  # 'hermes update' is the documented updater and I have no confirmed dry-run flag, so I do not guess one:
  # an unrecognised flag could run the real update. The updater reports "already up to date" itself.
  set_state hermes unknown "${v:-version unknown}; run apply to let 'hermes update' decide"
}

check_llama() {
  if [[ ! -d "$LLAMA_DIR/.git" ]]; then set_state llama skip "not built"; return; fi
  git -C "$LLAMA_DIR" fetch --quiet --tags --prune origin 2>/dev/null || { set_state llama unknown "git fetch failed"; return; }
  local cur; cur="$(git -C "$LLAMA_DIR" rev-parse --short HEAD)"
  if git -C "$LLAMA_DIR" rev-parse --verify --quiet "origin/$LLAMA_REF" >/dev/null; then
    local behind; behind="$(git -C "$LLAMA_DIR" rev-list --count "HEAD..origin/$LLAMA_REF")"
    if ((behind > 0)); then set_state llama update "$cur is $behind commits behind origin/$LLAMA_REF"
    else set_state llama current "$cur (origin/$LLAMA_REF)"; fi
  else
    set_state llama current "$cur, LLAMA_REF=$LLAMA_REF is a tag/commit (pinned); change LLAMA_REF to move"
  fi
}

hf_remote_sha() { # sha256 Hugging Face publishes for the LFS file (x-linked-etag)
  local h
  h="$(curl -sIL -m 30 "https://huggingface.co/${MODEL_REPO}/resolve/main/${MODEL_FILE}" 2>/dev/null || true)"
  awk 'tolower($1)=="x-linked-etag:" {gsub(/[\r"]/,"",$2); print $2; exit}' <<<"$h"
}
local_sha() { # cached beside the model; recomputed if the model is newer than the cache
  local c="$MODEL_PATH.sha256"
  if [[ ! -s "$c" || "$MODEL_PATH" -nt "$c" ]]; then
    log "Hashing $(basename "$MODEL_PATH") (one-off, a few seconds)" >&2
    sha256sum "$MODEL_PATH" | awk '{print $1}' >"$c"
  fi
  cat "$c"
}
check_model() {
  [[ -s "$MODEL_PATH" ]] || { set_state model skip "no model at $MODEL_PATH"; return; }
  local remote local_h; remote="$(hf_remote_sha)"
  if [[ ! "$remote" =~ ^[0-9a-f]{64}$ ]]; then set_state model unknown "could not read the Hugging Face checksum"; return; fi
  local_h="$(local_sha)"
  if [[ "$local_h" == "$remote" ]]; then set_state model current "${MODEL_REPO}/${MODEL_FILE} matches upstream"
  else set_state model update "upstream ${MODEL_FILE} changed (${local_h:0:8} -> ${remote:0:8})"; fi
}

check_firecrawl() {
  if [[ ! -d "$FC_DIR/.git" ]]; then set_state firecrawl skip "not installed (./70-selfhost-web.sh)"; return; fi
  git -C "$FC_DIR" fetch --quiet --tags origin 2>/dev/null || { set_state firecrawl unknown "git fetch failed"; return; }
  local latest cur latest_c
  latest="$(git -C "$FC_DIR" tag -l 'v[0-9]*.[0-9]*.[0-9]*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1 || true)"
  [[ -n "$latest" ]] || { set_state firecrawl unknown "no release tags found"; return; }
  cur="$(git -C "$FC_DIR" rev-parse HEAD)"; latest_c="$(git -C "$FC_DIR" rev-list -n1 "$latest")"
  local desc; desc="$(git -C "$FC_DIR" describe --tags --always)"
  if [[ "$cur" == "$latest_c" ]] || ! git -C "$FC_DIR" merge-base --is-ancestor "$cur" "$latest_c"; then
    set_state firecrawl current "$desc (latest release $latest)"   # on it, or already ahead of it
  else set_state firecrawl update "$desc -> $latest"; NEW_FC="$latest"; fi
}

image_state() { # image_state <component> <image> <container-id>
  local comp="$1" img="$2" cid="$3" running new
  [[ -n "$cid" ]] || { set_state "$comp" skip "container not found"; return; }
  have docker || { set_state "$comp" skip "docker missing"; return; }
  running="$(sudo docker inspect -f '{{.Image}}' "$cid" 2>/dev/null || true)"
  sudo docker pull -q "$img" >/dev/null 2>&1 || { set_state "$comp" unknown "docker pull $img failed"; return; }
  new="$(sudo docker image inspect -f '{{.Id}}' "$img" 2>/dev/null || true)"
  if [[ -n "$new" && "$new" == "$running" ]]; then set_state "$comp" current "$img"
  else set_state "$comp" update "newer $img image pulled (not yet running)"; fi
}
check_searxng() { image_state searxng searxng/searxng:latest "$(compose_container searxng)"; }
check_webui()   { image_state webui ghcr.io/open-webui/open-webui:main "$(sudo docker ps -aq --filter name='^open-webui$' 2>/dev/null | head -n1 || true)"; }

list_system() {
  if have checkupdates; then
    local u; u="$(checkupdates 2>/dev/null | grep -E '^(mesa|vulkan-radeon|vulkan-icd-loader|libdrm|linux|linux-firmware|docker|docker-compose|cmake|ninja|shaderc) ' || true)"
    if [[ -n "$u" ]]; then echo "System packages with updates (not applied; run 'sudo pacman -Syu' yourself):"; sed 's/^/  /' <<<"$u"; fi
  else
    echo "(install pacman-contrib for 'checkupdates' to list relevant system package updates)"
  fi
}

# ---------- applies ----------
apply_hermes() {
  local before after; before="$(hermes --version </dev/null 2>&1 | head -n1 || true)"
  hermes update
  after="$(hermes --version </dev/null 2>&1 | head -n1 || true)"
  ok "hermes: ${before:-?} -> ${after:-?}  (it restarts the gateway itself)"
}

apply_llama() {
  local prev_commit prev_bin="$LLAMA_BIN.prev"
  prev_commit="$(git -C "$LLAMA_DIR" rev-parse --short HEAD)"
  [[ -x "$LLAMA_BIN" ]] && cp -a "$LLAMA_BIN" "$prev_bin"
  if "$ROOT_DIR/20-build-llama.sh" && [[ -x "$LLAMA_BIN" ]]; then
    sudo systemctl restart "$SERVICE_NAME"
    log "Waiting for llama-server to load the model"
    if wait_for_server 180; then ok "llama.cpp $prev_commit -> $(git -C "$LLAMA_DIR" rev-parse --short HEAD), serving"; rm -f "$prev_bin"; return 0; fi
    warn "new build did not serve /health"
  else
    warn "build failed"
  fi
  if [[ -x "$prev_bin" ]]; then
    warn "restoring the previous binary ($prev_commit)"
    mkdir -p "$(dirname "$LLAMA_BIN")"; cp -a "$prev_bin" "$LLAMA_BIN"
    sudo systemctl restart "$SERVICE_NAME"
    wait_for_server 180 && ok "rolled back; serving the old build. The source tree is still at the new commit: git -C $LLAMA_DIR checkout $prev_commit to match." \
                        || warn "still not serving: journalctl -u $SERVICE_NAME -n 50"
  fi
  return 1
}

apply_model() {
  local url="https://huggingface.co/${MODEL_REPO}/resolve/main/${MODEL_FILE}" remote got
  remote="$(hf_remote_sha)"
  local free need
  free="$(df -BG --output=avail "$MODEL_DIR" | tail -n1 | tr -dc '0-9')"
  need=$(( $(stat -c %s "$MODEL_PATH") / 1073741824 + 2 ))
  ((free >= need)) || { warn "need about ${need} GB free in $MODEL_DIR, have ${free}"; return 1; }
  log "Downloading the new ${MODEL_FILE} beside the old one"
  curl -fL --retry 5 --retry-delay 5 -C - -o "$MODEL_PATH.part" "$url" || { warn "download failed; old model untouched"; return 1; }
  got="$(sha256sum "$MODEL_PATH.part" | awk '{print $1}')"
  if [[ "$got" != "$remote" ]]; then warn "checksum mismatch (got ${got:0:8}, want ${remote:0:8}); old model untouched"; rm -f "$MODEL_PATH.part"; return 1; fi
  mv "$MODEL_PATH" "$MODEL_PATH.old"; mv "$MODEL_PATH.part" "$MODEL_PATH"; echo "$got" >"$MODEL_PATH.sha256"
  sudo systemctl restart "$SERVICE_NAME"
  if wait_for_server 180; then ok "new model serving"; rm -f "$MODEL_PATH.old"; return 0; fi
  warn "new model did not load; restoring the old file"
  mv -f "$MODEL_PATH.old" "$MODEL_PATH"; rm -f "$MODEL_PATH.sha256"; sudo systemctl restart "$SERVICE_NAME"
  return 1
}

apply_firecrawl() {
  [[ -n "${NEW_FC:-}" ]] || { warn "no new Firecrawl tag recorded"; return 1; }
  upsert_local FIRECRAWL_REF "$NEW_FC"; ok "FIRECRAWL_REF=$NEW_FC saved in config.local.env"
  FIRECRAWL_REF="$NEW_FC" "$ROOT_DIR/70-selfhost-web.sh" update
}
apply_searxng() { "$ROOT_DIR/70-selfhost-web.sh" update; }

apply_webui() {
  local bind
  bind="$(sudo docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' open-webui 2>/dev/null | awk -F= '$1=="HOST"{print $2; exit}')"
  OPENWEBUI_BIND="${bind:-127.0.0.1}" "$ROOT_DIR/60-hermes-frontends.sh" webui-container
}

# ---------- run ----------
log "Checking for updates ($(date '+%F %H:%M'))"
NEW_FC=""
for c in "${WANT[@]}"; do "check_$c"; done

printf '\n%-10s %-9s %s\n' COMPONENT STATUS DETAIL
n=0
for c in "${WANT[@]}"; do
  printf '%-10s %-9s %s\n' "$c" "${STATE[$c]}" "${NOTE[$c]}"
  [[ "${STATE[$c]}" == update ]] && n=$((n + 1))
done
echo; list_system; echo

if [[ "$MODE" == check ]]; then
  ((n)) && echo "$n update(s) available. Apply with: ./80-update.sh apply" || echo "Nothing flagged. (Hermes is only checked when you apply.)"
  exit 0
fi

todo=()
for c in "${WANT[@]}"; do [[ "${STATE[$c]}" == update || "${STATE[$c]}" == unknown && "$c" == hermes ]] && todo+=("$c"); done
((${#todo[@]})) || { echo "Nothing to apply."; exit 0; }
confirm "Apply: ${todo[*]}?" || { echo "Aborted."; exit 0; }

failed=()
for c in "${todo[@]}"; do
  log "Updating $c"
  "apply_$c" || failed+=("$c")
done
echo
if ((${#failed[@]})); then warn "Failed: ${failed[*]}"; exit 1; fi
ok "Done: ${todo[*]}"
