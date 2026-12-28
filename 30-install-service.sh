#!/usr/bin/env bash
# Downloads the model and installs llama-server as a systemd service (OpenAI-compatible API).
source "$(dirname "$0")/lib.sh"
require_user

[[ -x "$LLAMA_BIN" ]] || die "$LLAMA_BIN not found. Run ./20-build-llama.sh first."

# --- Model download (resumable; split models "NAME-00001-of-0000N.gguf" fetch every part) ------------
mkdir -p "$(dirname "$MODEL_PATH")"
parts=("$MODEL_FILE")
if [[ "$MODEL_FILE" =~ ^(.*-)00001-of-([0-9]{5})\.gguf$ ]]; then
  parts=(); n=$((10#${BASH_REMATCH[2]}))
  for ((i = 1; i <= n; i++)); do parts+=("$(printf '%s%05d-of-%s.gguf' "${BASH_REMATCH[1]}" "$i" "${BASH_REMATCH[2]}")"); done
fi
for part in "${parts[@]}"; do
  dest="$MODEL_DIR/${MODEL_SUBDIR:+$MODEL_SUBDIR/}$part"
  if [[ -s "$dest" ]]; then ok "Present: $dest"; continue; fi
  url="https://huggingface.co/${MODEL_REPO}/resolve/main/${part}"
  log "Downloading $url"
  curl -fL --retry 5 --retry-delay 5 -C - -o "$dest.part" "$url" \
    || die "Download failed. Check MODEL_REPO/MODEL_FILE in config.env (gated models need a login). Re-running resumes."
  mv "$dest.part" "$dest"
  ok "Saved $(du -h "$dest" | cut -f1) to $dest"
done

# --- systemd unit --------------------------------------------------------------
# -np N       : parallel slots. With --kv-unified they share one KV pool of -c tokens (no splitting).
# --jinja     : use the model's chat template; required for native tool calls (Hermes).
# --flash-attn: needed for a quantized V cache.
env_line=""
[[ -n "$VK_DEVICE" ]] && env_line="Environment=GGML_VK_VISIBLE_DEVICES=${VK_DEVICE}"

# Only pass --cache-ram if this build knows it (captured first: 'cmd | grep -q' + pipefail = false negatives).
help_txt="$("$LLAMA_BIN" --help 2>&1 || true)"
cache_flags=""
if grep -q -- '--cache-ram' <<<"$help_txt"; then
  cache_flags="--cache-ram ${CACHE_RAM_MIB}"
  if [[ -n "${CTX_CHECKPOINTS:-}" ]]; then cache_flags+=" --ctx-checkpoints ${CTX_CHECKPOINTS}"; fi
else
  warn "This llama.cpp build has no --cache-ram. Re-run ./20-build-llama.sh to get host-RAM prompt caching."
fi
np_n="${SLOTS:-1}"; slot_flags=""
if [[ "$np_n" =~ ^[0-9]+$ ]] && ((np_n > 1)); then
  if grep -q -- '--kv-unified' <<<"$help_txt"; then slot_flags="--kv-unified"
  else warn "This llama.cpp build has no --kv-unified: -np $np_n would split the context. Using one slot; run ./80-update.sh apply llama."; np_n=1; fi
fi
tmpl_flags=""
if [[ -n "${CHAT_TEMPLATE_KWARGS:-}" ]]; then
  if grep -q -- '--chat-template-kwargs' <<<"$help_txt"; then tmpl_flags="--chat-template-kwargs '${CHAT_TEMPLATE_KWARGS}'"
  else warn "This llama.cpp build has no --chat-template-kwargs; update it (./80-update.sh apply llama)."; fi
fi
dev_flags=""
if [[ -n "${GPU_DEVICES:-}" ]]; then
  grep -q -- '--device' <<<"$help_txt" || die "This llama.cpp build has no --device; update it (./80-update.sh apply llama)."
  dev_flags="--device ${GPU_DEVICES}"
  [[ -n "${TENSOR_SPLIT:-}" ]] && dev_flags+=" --split-mode layer --tensor-split ${TENSOR_SPLIT}"
  [[ -z "$VK_DEVICE" ]] || { warn "VK_DEVICE is ignored while GPU_DEVICES is set (it would renumber the devices)."; env_line=""; }
fi
mem_line=""
if [[ -n "${SERVICE_MEMORY_MAX:-}" ]]; then mem_line="MemoryMax=${SERVICE_MEMORY_MAX}"; fi

unit="/etc/systemd/system/${SERVICE_NAME}.service"
log "Writing $unit"
sudo tee "$unit" >/dev/null <<EOF
[Unit]
Description=llama.cpp server on AMD MI25 (${BACKEND})
After=network-online.target
Wants=network-online.target

[Service]
User=${USER}
Group=$(id -gn)
SupplementaryGroups=render video
${env_line}
ExecStart=${LLAMA_BIN} \\
  -m ${MODEL_PATH} \\
  --alias ${MODEL_ALIAS} \\
  --host ${LISTEN_HOST} --port ${PORT} \\
  -c ${CTX_SIZE} -ngl ${GPU_LAYERS} -np ${np_n} ${slot_flags} ${dev_flags} \\
  --flash-attn on \\
  --cache-type-k ${KV_CACHE_TYPE} --cache-type-v ${KV_CACHE_TYPE} \\
  ${cache_flags} \\
  --jinja ${tmpl_flags} ${EXTRA_ARGS}
Restart=on-failure
RestartSec=5
TimeoutStartSec=600
LimitMEMLOCK=infinity
${mem_line}

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable "$SERVICE_NAME"
sudo systemctl restart "$SERVICE_NAME"   # restart, not just --now: a running service must pick up changed flags

if [[ "${NO_WAIT:-0}" == 1 ]]; then ok "Service restarted (not waiting: caller checks health)"; exit 0; fi

log "Waiting for the model to load (first start can take a few minutes)"
if wait_for_server 300; then
  ok "Server is up at http://127.0.0.1:${PORT}/v1"
else
  warn "Server did not become healthy. Inspect: journalctl -u ${SERVICE_NAME} -e --no-pager"
  exit 1
fi
