#!/usr/bin/env bash
# Switch the model llama-server serves, with automatic fallback if the new one will not load.
#
#   ./35-switch-model.sh list
#   ./35-switch-model.sh gpt-oss-20b [--ctx N] [--kv f16|q8_0|q4_0]
#   ./35-switch-model.sh qwen3-14b
#   ./35-switch-model.sh qwen3-14b-heretic | qwen3-14b-huihui   (refusals removed)
#   ./35-switch-model.sh qwen3-8b          (the original model)
#   ./35-switch-model.sh deepseek-v4-flash (284B MoE, 13B active; for the big-RAM machine: ~145 GiB of RAM)
#   ./35-switch-model.sh deepseek-v4-flash-abliterated (huihui-ai refusal-removed 0731 build; picks its largest Q4 file, else Q2)
#   ./35-switch-model.sh qwen35-397b       (397B MoE, 17B active, UD-Q3_K_XL ~170 GiB; qwen35-397b-q4: UD-Q4_K_S ~217 GiB)
#   ./35-switch-model.sh inkling2-mini     (26B looped MoE, 3.4B active; experts partly in RAM; text only)
#   ./35-switch-model.sh qwen36-35b-a3b-abliterated (same model, refusals removed)
#   ./35-switch-model.sh qwen36-35b-a3b    (35B MoE: experts live in system RAM, the rest on the GPU; needs ~32 GB RAM)
#
# What it does: checks the download exists on Hugging Face and that the disk has room, writes the new model settings to
# config.local.env, runs 30-install-service.sh (download + systemd unit + restart), waits for /health, runs 99-verify.sh
# (includes a tool-call test) and tells Hermes the context size. If the server crash-loops (usually out of VRAM) it retries
# with a smaller KV cache, and if that fails too it puts your previous settings back. Model files are never deleted.
source "$(dirname "$0")/lib.sh"
require_user
export PATH="$HOME/.local/bin:$PATH"
LOCAL="$ROOT_DIR/config.local.env"

profile() { # sets P_REPO P_FILE P_CTX P_KVS(array: tried in order) P_EXTRA P_NOTE
  P_FILE=""; P_MOES=(""); P_CACHE=""; P_TMPL=""; P_SHARD=""; P_MATCH=""; P_SUBDIR=""; P_MINRAM=30
  local yarn="--rope-scaling yarn --rope-scale 2 --yarn-orig-ctx 32768"
  case "$1" in
    gpt-oss-20b)
      P_REPO="ggml-org/gpt-oss-20b-GGUF"; P_FILE="gpt-oss-20b-mxfp4.gguf"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_EXTRA=""; P_ROOM=1
      P_NOTE="OpenAI open-weight MoE (21B total, 3.6B active), adjustable reasoning, strong tool calling. ~12-13 GB. Native 128K context, no YaRN. Small KV cache: room for two agents." ;;
    qwen3-14b)
      P_REPO="Qwen/Qwen3-14B-GGUF"; P_FILE="Qwen3-14B-Q4_K_M.gguf"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_EXTRA="$yarn"; P_ROOM=0
      P_NOTE="Dense 14B, same family and chat template as your current 8B, thinking mode. ~9 GB; the 64K KV cache is what makes it tight." ;;
    qwen3-14b-heretic)
      P_REPO="RootMonsteR/Qwen3-14B-Abliterated-GGUF"; P_FILE="qwen3-14b-abliterated-Q4_K_M.gguf"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_EXTRA="$yarn"; P_ROOM=0
      P_NOTE="Qwen3-14B with refusals removed (Heretic, author-reported KL 0.033, ~90% fewer refusals). Same size and template as qwen3-14b. Uploader's own numbers only." ;;
    qwen3-14b-huihui)
      P_REPO="bartowski/huihui-ai_Qwen3-14B-abliterated-GGUF"; P_FILE="huihui-ai_Qwen3-14B-abliterated-Q4_K_M.gguf"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_EXTRA="$yarn"; P_ROOM=0
      P_NOTE="Qwen3-14B with refusals removed (huihui-ai abliteration, imatrix quants by bartowski). ~9 GB." ;;
    qwen3-8b)
      P_REPO="unsloth/Qwen3-8B-GGUF"; P_FILE="Qwen3-8B-Q4_K_M.gguf"; P_CTX=65536; P_KVS=(q8_0); P_EXTRA="$yarn"; P_ROOM=1
      P_NOTE="The original model from the first install. ~5 GB." ;;
    qwen36-35b-a3b|qwen36-35b-a3b-abliterated)
      P_CTX=65536; P_KVS=(q8_0 q4_0); P_ROOM=0
      P_MOES=(18 24 30 36 99); P_CACHE=4096
      P_EXTRA="--temp 0.6 --top-p 0.95 --top-k 20 --min-p 0"
      if [[ "$1" == qwen36-35b-a3b-abliterated ]]; then
        P_REPO="Youssofal/Qwen3.6-35B-A3B-Abliterated-Heretic-GGUF"; P_MATCH="Q4_K_M Q4_K_S"
        P_NOTE="Qwen3.6 35B MoE, abliterated (Heretic: refusals removed), Q4_K_M (~21 GB; file name read from the repo). No safety tuning: keep Hermes approvals on, no --yolo, LAN only."
      else
        P_REPO="unsloth/Qwen3.6-35B-A3B-GGUF"; P_FILE="Qwen3.6-35B-A3B-UD-Q4_K_M.gguf"
        P_NOTE="Qwen3.6 35B MoE (~3B active), unsloth UD-Q4_K_M (22 GB)."
      fi
      P_NOTE="$P_NOTE --n-cpu-moe keeps the experts of N layers in RAM, the rest on the GPU: tries 18, 24, 30, 36, then all (lower N = faster, more VRAM). With 56+ GB RAM the weights are locked in RAM and the prompt cache is 16 GB; with less, 4 GB. Sampling: Qwen's coding/thinking recommendation." ;;
    inkling2-mini)
      P_REPO="ggml-org/Inkling-2-Mini-GGUF"; P_FILE="Inkling-2-Mini-IQ4_NL.gguf"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_ROOM=0
      P_MOES=(8 12 16 20 99); P_CACHE=4096; P_TMPL='{"reasoning_effort":"medium"}'; P_EXTRA=""
      P_NOTE="Thinking Machines Inkling 2 Mini: 26.4B total, 3.4B active, looped MoE (middle layers run 3x, each pass has its own KV). IQ4_NL 17.6 GB (older quant type than NVFP4, safer on Vulkan). --n-cpu-moe tries 8, 12, 16, 20, then all. Text only (no mmproj loaded). Reasoning effort set to medium (default is high: slower); change it in CHAT_TEMPLATE_KWARGS or per request. Vendor warns it can take destructive actions: keep Hermes approvals on, no --yolo." ;;
    deepseek-v4-flash)
      P_REPO="unsloth/DeepSeek-V4-Flash-0731-GGUF"; P_SHARD="UD-Q4_K_XL"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_ROOM=1
      P_MOES=(999 cpu); P_CACHE=16384; P_MINRAM=180; P_EXTRA=""
      P_NOTE="DeepSeek-V4-Flash-0731, 284B total / 13B active, 155 GB split download. UD-Q4_K_XL has the same bit-exact experts as the lossless Q8 and keeps attention in Q8_0 (the Q8 file keeps it in BF16, too big for a 16 GB card). All experts in RAM; attention on the GPU if there is one, else everything on the CPU. Needs a current llama.cpp." ;;
    deepseek-v4-flash-abliterated)
      P_REPO="huihui-ai/Huihui-DeepSeek-V4-Flash-0731-abliterated-GGUF"; P_MATCH='Q4_K Q4 Q2_K Q2'; P_CTX=65536; P_KVS=(q8_0 q4_0); P_ROOM=1
      P_MOES=(999 cpu); P_CACHE=16384; P_MINRAM=180; P_EXTRA=""
      P_NOTE="huihui-ai's abliterated (refusals removed) DeepSeek-V4-Flash-0731. File names are read from the repo at switch time: first match of Q4_K, Q4, Q2_K, Q2. The repo also targets the ds4 engine; if mainline llama.cpp cannot load it, your previous model comes back. No safety tuning: keep Hermes approvals on." ;;
    qwen35-397b|qwen35-397b-q4)
      P_REPO="unsloth/Qwen3.5-397B-A17B-GGUF"; P_CTX=65536; P_KVS=(q8_0 q4_0); P_ROOM=1
      P_MOES=(999 cpu); P_CACHE=16384; P_EXTRA="--temp 0.6 --top-p 0.95 --top-k 20 --min-p 0"
      if [[ "$1" == qwen35-397b-q4 ]]; then P_SHARD="UD-Q4_K_S"; P_MINRAM=240; else P_SHARD="UD-Q3_K_XL"; P_MINRAM=200; fi
      P_NOTE="Qwen3.5-397B-A17B (${P_SHARD}), split download. 17B active, so slower per token than DeepSeek-V4-Flash. All experts in RAM; attention on the GPU if there is one. Q3_K_XL (~170 GiB) leaves headroom in a 256 GB container; Q4_K_S (~217 GiB) is closer to full quality but tight there." ;;
    *) return 1 ;;
  esac
}
PROFILES=(gpt-oss-20b qwen3-14b qwen3-14b-heretic qwen3-14b-huihui qwen3-8b qwen36-35b-a3b qwen36-35b-a3b-abliterated inkling2-mini deepseek-v4-flash deepseek-v4-flash-abliterated qwen35-397b qwen35-397b-q4)

upsert_local() { # upsert_local KEY VALUE
  local tmp; tmp="$(mktemp)"; touch "$LOCAL"
  grep -v "^$1=" "$LOCAL" >"$tmp" || true
  printf '%s="%s"\n' "$1" "$2" >>"$tmp"; cat "$tmp" >"$LOCAL"; rm -f "$tmp"
}

upsert_raw() { # single-quoted, so JSON quotes survive sourcing
  local tmp; tmp="$(mktemp)"; touch "$LOCAL"
  grep -v "^$1=" "$LOCAL" >"$tmp" || true
  printf "%s='%s'\n" "$1" "$2" >>"$tmp"; cat "$tmp" >"$LOCAL"; rm -f "$tmp"
}

vram_line() { # used/total per card: Vega 10 from sysfs, NVIDIA from nvidia-smi
  local d dev used total found=0
  for d in /sys/class/drm/card[0-9]*/device; do
    [[ -r "$d/vendor" && "$(cat "$d/vendor")" == 0x1002 ]] || continue
    dev="$(cat "$d/device" 2>/dev/null || true)"
    [[ "$dev" =~ ^0x68[67][0-9a-f]$ ]] || continue
    used="$(cat "$d/mem_info_vram_used" 2>/dev/null || echo 0)"; total="$(cat "$d/mem_info_vram_total" 2>/dev/null || echo 0)"
    ((total > 0)) && { printf 'VRAM MI25: %d MiB of %d MiB (%d MiB free)\n' $((used >> 20)) $((total >> 20)) $(((total - used) >> 20)); found=1; }
  done
  if command -v nvidia-smi >/dev/null; then
    nvidia-smi --query-gpu=name,memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null \
      | while IFS=, read -r n u t; do printf 'VRAM %s: %d MiB of %d MiB (%d MiB free)\n' "${n# }" "$u" "$t" $((t - u)); done
    found=1
  fi
  ((found)) || true
}

do_list() {
  local p f sz mark
  printf '%-19s %-9s %s\n' PROFILE ON-DISK DESCRIPTION
  for p in "${PROFILES[@]}"; do
    profile "$p"
    if [[ -n "$P_SHARD" ]]; then f="$MODEL_DIR/$P_SHARD"; elif [[ -n "$P_MATCH" ]]; then f="$MODEL_DIR/${P_REPO##*/}"; else f="$MODEL_DIR/$P_FILE"; fi
    sz="no"; [[ -e "$f" ]] && sz="$(du -sh "$f" | cut -f1)"
    mark=""; [[ -n "$P_FILE" && "$P_FILE" == "$MODEL_FILE" || -n "$P_SHARD" && "$MODEL_FILE" == "$P_SHARD/"* || -n "$P_MATCH" && "$MODEL_REPO" == "$P_REPO" ]] && mark="  <- serving now"
    printf '%-19s %-9s %s%s\n' "$p" "$sz" "$P_NOTE" "$mark"
  done
  echo; echo "Currently configured: ${MODEL_REPO} / ${MODEL_FILE} (pool ${CTX_SIZE} tokens, Hermes ${HERMES_CTX}, slots ${SLOTS:-1}, KV ${KV_CACHE_TYPE})"
  vram_line || true
}

resolve_shards() { # sets P_FILE (first part, relative to MODEL_DIR), SHARD_BYTES and SHARD_FILES from the Hugging Face file list
  # P_SHARD: a folder holding one quant (all its .gguf parts are used).
  # P_MATCH: space-separated patterns tried in order against the file names in the repo root; if no root file matches,
  #          a FOLDER whose name matches is used instead (many repos keep each quant in its own folder).
  local json out folder="$P_SHARD" pats="$P_MATCH" pass
  for pass in 1 2; do
    json="$(curl -fsSL -m 60 "https://huggingface.co/api/models/${P_REPO}/tree/main/${folder}" 2>/dev/null)" \
      || die "Could not list https://huggingface.co/${P_REPO}/tree/main/${folder} (renamed, removed or gated?). Browse the repo and set MODEL_REPO / MODEL_FILE yourself."
    out="$(P_MATCH="$pats" python3 -c '
import json,os,re,sys
items=json.load(sys.stdin)
fs=[f for f in items if f.get("type")=="file" and f["path"].endswith(".gguf") and not re.search(r"mmproj|dspark|draft|mtp",os.path.basename(f["path"]),re.I)]
dirs=[d["path"] for d in items if d.get("type")=="directory"]
pats=os.environ.get("P_MATCH","").split()
def m(p,name): return re.search(r"(^|[-_.])"+re.escape(p)+r"([-_.]|$)",name,re.I)
if pats:
    for p in pats:
        hit=[f for f in fs if m(p,os.path.basename(f["path"]))]
        if hit:
            groups={}
            for f in hit: groups.setdefault(re.sub(r"-\d{5}-of-\d{5}\.gguf$","",f["path"]),[]).append(f)
            fs=max(groups.values(),key=lambda g:sum(x.get("size",0) for x in g)); break
        d=[x for x in dirs if m(p,os.path.basename(x))]
        if d: print("DIR", sorted(d)[0]); sys.exit()
    else: fs=[]
fs.sort(key=lambda f:f["path"])
first=next((f["path"] for f in fs if "-00001-of-" in f["path"]), fs[0]["path"] if len(fs)==1 else "")
print(first or "-", sum(f.get("size",0) for f in fs), *[f["path"] for f in fs])' <<<"$json")"
    if [[ "$out" == DIR\ * && $pass == 1 ]]; then folder="${out#DIR }"; pats=""; continue; fi
    break
  done
  [[ "$out" != DIR\ * ]] || die "Folder ${folder} in ${P_REPO} holds no usable .gguf file."
  read -r P_FILE SHARD_BYTES SHARD_FILES <<<"$out"
  [[ -n "$P_FILE" && "$P_FILE" != "-" ]] || die "No usable .gguf file found in ${P_REPO}/${folder} (looked for: ${P_MATCH:-any}). A folder with several unrelated .gguf files needs MODEL_FILE set by hand."
  P_SUBDIR=""
  # Root-level files get their own local folder; files inside a repo folder already carry that folder in their path.
  if [[ -n "$P_MATCH" && "$P_FILE" != */* ]]; then P_SUBDIR="${P_REPO##*/}"; fi
  return 0
}

remote_size() { # echoes bytes, or nothing; returns non-zero if the URL does not resolve
  local url="https://huggingface.co/$1/resolve/main/$2" h code
  h="$(curl -sIL -m 30 -w '\nHTTPCODE:%{http_code}\n' "$url" 2>/dev/null || true)"
  code="$(awk -F: '/^HTTPCODE:/{print $2}' <<<"$h" | tail -n1)"
  [[ "$code" == 200 ]] || return 1
  awk 'tolower($1)=="content-length:" {gsub(/\r/,"",$2); v=$2} END{print v}' <<<"$h"
}

wait_model() { # 0 = healthy; 1 = crash-looping or timed out
  local i n0 n; n0="$(systemctl show -p NRestarts --value "$SERVICE_NAME" 2>/dev/null || echo 0)"
  for ((i = 0; i < 300; i++)); do
    if curl -fsS -m 3 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then return 0; fi
    n="$(systemctl show -p NRestarts --value "$SERVICE_NAME" 2>/dev/null || echo 0)"
    if [[ "$n" =~ ^[0-9]+$ && "$n0" =~ ^[0-9]+$ ]] && ((n >= n0 + 2)); then return 1; fi
    sleep 2
  done
  return 1
}

restore_previous() {
  warn "Putting the previous settings back"
  if [[ -f "$LOCAL.premodel" ]]; then cp "$LOCAL.premodel" "$LOCAL"; else rm -f "$LOCAL"; fi
  NO_WAIT=1 "$ROOT_DIR/30-install-service.sh" || true
  wait_model && ok "Previous model is serving again" || warn "Previous model did not come back either: journalctl -u $SERVICE_NAME -e --no-pager | tail -40"
}

do_switch() {
  local name="$1"; shift
  profile "$name" || die "unknown profile '$name' (try: ./35-switch-model.sh list)"
  local ctx="$P_CTX" kv_override=""
  while (($#)); do
    case "$1" in
      --ctx) ctx="${2:?--ctx needs a number}"; shift 2 ;;
      --kv)  kv_override="${2:?--kv needs f16, q8_0 or q4_0}"; shift 2 ;;
      *) die "unknown option '$1'" ;;
    esac
  done
  [[ "$ctx" =~ ^[0-9]+$ ]] || die "--ctx must be a number"
  ((ctx >= 65536)) || warn "Hermes wants a context of at least 64K; ${ctx} may be refused by it."
  local kvs=("${P_KVS[@]}"); [[ -n "$kv_override" ]] && kvs=("$kv_override")
  # Slots share one KV pool. Where VRAM allows (small KV per token), size it for both agents at once.
  local pool="$ctx"
  if ((${SLOTS:-1} > 1)) && ((P_ROOM == 1)); then pool=$((ctx + OPENCODE_CTX)); fi
  if ((${SLOTS:-1} > 1)) && ((P_ROOM == 0)) && [[ -z "${P_MOES[0]}" ]]; then
    warn "$name needs most of the 16 GB for a single 64K cache, so Hermes and OpenCode will SHARE ${pool} tokens: fine when they take turns, but requests fail if both are busy and together exceed it. Keep OpenCode's context small (OPENCODE_CTX) or use gpt-oss-20b."
  fi

  if [[ -n "$P_SHARD" || -n "$P_MATCH" ]]; then resolve_shards; fi
  log "Profile: $name  ($P_REPO / $P_FILE)"; echo "     $P_NOTE"
  local size need free
  local LD="$MODEL_DIR${P_SUBDIR:+/$P_SUBDIR}"
  if [[ -s "$MODEL_DIR/$P_FILE" && -z "$P_SHARD$P_MATCH" ]]; then ok "Already downloaded: $MODEL_DIR/$P_FILE"
  else
    if [[ -n "$P_SHARD$P_MATCH" ]]; then size="$SHARD_BYTES"
      local have_b=0 f; for f in $SHARD_FILES; do [[ -f "$LD/$f" ]] && have_b=$((have_b + $(stat -c %s "$LD/$f"))); done
      size=$((size - have_b)); ((size > 0)) || size=0
    else size="$(remote_size "$P_REPO" "$P_FILE")"; fi || die "https://huggingface.co/$P_REPO/resolve/main/$P_FILE did not answer 200. The repo or file name may have changed: browse https://huggingface.co/$P_REPO and set MODEL_REPO / MODEL_FILE in config.local.env."
    if [[ "$size" =~ ^[0-9]+$ ]]; then
      mkdir -p "$MODEL_DIR"; need=$((size / 1073741824 + 2))
      free="$(df -BG --output=avail "$MODEL_DIR" | tail -n1 | tr -dc '0-9')"
      ((free >= need)) || die "Need about ${need} GB free in $MODEL_DIR, have ${free} GB."
      ok "Download is $((size / 1048576)) MiB, ${free} GB free"
    fi
  fi

  [[ -f "$LOCAL" ]] && cp "$LOCAL" "$LOCAL.premodel" || rm -f "$LOCAL.premodel"
  local old_ctx="$HERMES_CTX" kv moe combo extra tried=()
  # With two cards (or one big one), mid-size MoE models fit in VRAM: try no offload first.
  if [[ -n "${P_MOES[0]}" ]] && ((P_MINRAM < 100)) && (( ${GPU_VRAM_GB:-16} >= 28 )); then P_MOES=(none "${P_MOES[@]}"); fi
  for kv in "${kvs[@]}"; do for moe in "${P_MOES[@]}"; do tried+=("$kv|$moe"); done; done
  if [[ -n "${P_MOES[0]}" ]]; then
    if ! grep -q -- '--n-cpu-moe' <<<"$("$LLAMA_BIN" --help 2>&1 || true)"; then
      die "This llama.cpp build has no --n-cpu-moe. Run ./80-update.sh apply llama (or ./20-build-llama.sh) first."; fi
    free_ram="$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)"
    if ((free_ram < P_MINRAM)); then
      if ((P_MINRAM >= 100)); then die "$name needs about ${P_MINRAM} GB of RAM; this system (or container) has ${free_ram} GB."; fi
      warn "Only ${free_ram} GB of RAM detected; this model keeps ~15 GB of weights in RAM plus the OS and Docker stack. It may be killed for memory."
    fi
  fi
  # Expert layers run on the CPU: use one thread per physical core (SMT siblings only fight over the same memory bandwidth).
  # nproc honours container/cpuset limits; divide by SMT width to get cores.
  local thr tpc; tpc="$(lscpu 2>/dev/null | awk -F: '/^Thread\(s\) per core/{gsub(/ /,"",$2); print $2}')"
  [[ "$tpc" =~ ^[1-9]$ ]] || tpc=1; thr=$(( $(nproc) / tpc )); ((thr >= 2)) || thr="$(nproc)"
  local has_gpu=0; compgen -G "/dev/dri/renderD*" >/dev/null && has_gpu=1
  # Plenty of RAM (56+ GB): lock the weights so Docker/page-cache pressure cannot evict experts mid-run,
  # and give the prompt cache 16 GB instead of 4.
  local ram_gb lock=""; ram_gb="$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)"
  if ((P_MINRAM < 100)) && [[ -n "${P_MOES[0]}" ]] && ((ram_gb >= 56)); then
    # llama.cpp b10875 (Sep 2026) replaced --mlock/--no-mmap with --load-mode. "mlock" mode reads the weights into
    # RAM without mmap and locks them, so only the CPU-side experts are held, not the GPU layers too.
    local lhelp; lhelp="$("$LLAMA_BIN" --help 2>&1 || true)"
    if grep -q -- '--load-mode' <<<"$lhelp"; then lock="--load-mode mlock"
    elif grep -q -- '--mlock' <<<"$lhelp"; then lock="--mlock"
    else lock=""; fi
    [[ "$P_CACHE" == 4096 ]] && P_CACHE=16384
    ok "${ram_gb} GB RAM: ${lock:+weights locked in RAM ($lock), }prompt cache 16 GB"
  fi
  for combo in "${tried[@]}"; do
    kv="${combo%%|*}"; moe="${combo##*|}"; extra="$P_EXTRA"
    if [[ "$moe" == none ]]; then :                                                               # all on the GPU(s)
    elif [[ "$moe" == cpu ]]; then extra="$extra -ngl 0 -t $thr -tb $thr -b 2048 -ub 512"            # no GPU, or GPU attempt failed
    elif [[ -n "$moe" ]]; then
      [[ "$moe" == 999 && $has_gpu == 0 ]] && continue                                             # no render node: skip straight to CPU-only
      if ((P_MINRAM >= 100)); then extra="$extra --n-cpu-moe $moe -t $thr -tb $thr -b 4096 -ub 4096"  # big batches let the GPU do prompt reading
      else extra="$extra --n-cpu-moe $moe -t $thr -tb $thr -b 2048 -ub 1024 $lock"; fi   # bigger micro-batches: faster prompt reading with experts in RAM
    fi
    log "Trying ${name} with KV cache ${kv}${moe:+, experts: $moe}, pool ${pool} tokens (Hermes ${ctx}), ${SLOTS:-1} slot(s)"
    upsert_local MODEL_REPO "$P_REPO"; upsert_local MODEL_FILE "$P_FILE"
    if [[ -n "$P_SUBDIR" ]]; then upsert_local MODEL_SUBDIR "$P_SUBDIR"; elif grep -q "^MODEL_SUBDIR=" "$LOCAL" 2>/dev/null; then grep -v "^MODEL_SUBDIR=" "$LOCAL" >"$LOCAL.tmp" || true; cat "$LOCAL.tmp" >"$LOCAL"; rm -f "$LOCAL.tmp"; fi
    upsert_local CTX_SIZE "$pool"; upsert_local HERMES_CTX "$ctx"; upsert_local KV_CACHE_TYPE "$kv"; upsert_local EXTRA_ARGS "$extra"
    if [[ -n "$P_TMPL" ]]; then upsert_raw CHAT_TEMPLATE_KWARGS "$P_TMPL"
    elif grep -q '^CHAT_TEMPLATE_KWARGS=.*reasoning_effort' "$LOCAL" 2>/dev/null; then grep -v '^CHAT_TEMPLATE_KWARGS=' "$LOCAL" >"$LOCAL.tmp" || true; cat "$LOCAL.tmp" >"$LOCAL"; rm -f "$LOCAL.tmp"; fi
    if [[ -n "$P_CACHE" ]]; then upsert_local CACHE_RAM_MIB "$P_CACHE"
    elif grep -Eq '^CACHE_RAM_MIB="(4096|16384)"$' "$LOCAL" 2>/dev/null; then grep -v '^CACHE_RAM_MIB=' "$LOCAL" >"$LOCAL.tmp" || true; cat "$LOCAL.tmp" >"$LOCAL"; rm -f "$LOCAL.tmp"; fi
    if ! NO_WAIT=1 "$ROOT_DIR/30-install-service.sh"; then warn "service install failed (download?)"; restore_previous; exit 1; fi
    log "Waiting for the model to load"
    if wait_model; then
      ok "$name is serving (KV ${kv}${moe:+, experts: $moe}, pool ${pool}, Hermes ${ctx})"; vram_line || true
      "$ROOT_DIR/99-verify.sh" || warn "99-verify.sh reported a problem; see above"
      if have hermes && [[ "$ctx" != "$old_ctx" ]]; then
        timeout 30 hermes config set model.context_length "$ctx" </dev/null >/dev/null 2>&1 \
          && ok "Hermes model.context_length = $ctx" || warn "set it yourself: hermes config set model.context_length $ctx"
      fi
      rm -f "$LOCAL.premodel"
      cat <<DONE

Done. Model name stays "${MODEL_ALIAS}", so Hermes and Open WebUI need no changes.
Old model files are still in ${MODEL_DIR}; switch back any time with ./35-switch-model.sh <profile>.
DONE
      return 0
    fi
    warn "did not become healthy with KV ${kv}${moe:+, experts: $moe}. Last server log lines:"
    journalctl -u "$SERVICE_NAME" -n 12 --no-pager 2>/dev/null | sed 's/^/     /' || true
  done
  restore_previous; exit 1
}

case "${1:-list}" in
  list) do_list ;;
  -h|--help) sed -n '2,19p' "$0" ;;
  *) do_switch "$@" ;;
esac
