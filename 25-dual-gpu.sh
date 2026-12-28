#!/usr/bin/env bash
# Use TWO GPUs (MI25 + an NVIDIA card such as a V100) for one model, both through Vulkan.
#
#   ./25-dual-gpu.sh setup [--split A,B] [--install-driver]   detect both cards, split layers between them, restart the server
#   ./25-dual-gpu.sh status                                    show devices, VRAM and the current split
#   ./25-dual-gpu.sh off                                       back to one card
#
# How it works: llama.cpp's Vulkan backend sees both cards (RADV for the MI25, NVIDIA's own Vulkan driver for the V100)
# and splits the model by layers (--split-mode layer). The cards work one after the other for each token, so this
# mainly buys VRAM (16 + 16 = 32 GB): mid-size models fit with no offload to system RAM.
# The default split follows each card's VRAM. The V100 is the faster card, so if the model fits with room to spare,
# giving it more layers (e.g. --split 3,2 with the V100 first) is quicker.
#
# V100 driver: NVIDIA's 580 series is the LAST driver for Volta. Arch's default nvidia packages (590+) ignore it,
# so it needs nvidia-580xx-dkms + nvidia-580xx-utils from the AUR. --install-driver installs them with paru/yay.
source "$(dirname "$0")/lib.sh"
require_user
cd "$ROOT_DIR"
LOCAL="$ROOT_DIR/config.local.env"

upsert_local() {
  local tmp; tmp="$(mktemp)"; touch "$LOCAL"
  grep -v "^$1=" "$LOCAL" >"$tmp" || true
  printf '%s="%s"\n' "$1" "$2" >>"$tmp"; cat "$tmp" >"$LOCAL"; rm -f "$tmp"
}
drop_local() { [[ -f "$LOCAL" ]] || return 0; local tmp; tmp="$(mktemp)"; grep -v "^$1=" "$LOCAL" >"$tmp" || true; cat "$tmp" >"$LOCAL"; rm -f "$tmp"; }

list_devices() { # "name|description|MiB" per llama.cpp device
  "$LLAMA_BIN" --list-devices 2>/dev/null \
    | sed -nE 's/^[[:space:]]*(Vulkan[0-9]+):[[:space:]]*(.*)[[:space:]]+\(([0-9]+) MiB.*$/\1|\2|\3/p'
}

nvidia_check() {
  local pci; pci="$(lspci -nn 2>/dev/null | grep -i '\[10de:' | grep -iE 'vga|3d|display' || true)"
  [[ -n "$pci" ]] || die "No NVIDIA card on the PCI bus. Check it is seated and powered (lspci -nn | grep -i nvidia)."
  if nvidia-smi -L >/dev/null 2>&1; then ok "NVIDIA driver: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader | head -n1)"; return 0; fi
  warn "NVIDIA card present but no working driver:"; echo "     $pci"
  local helper=""; command -v paru >/dev/null && helper=paru; [[ -z "$helper" ]] && command -v yay >/dev/null && helper=yay
  if ((INSTALL_DRIVER)); then
    [[ -n "$helper" ]] || die "No AUR helper (paru or yay). Install one, or build nvidia-580xx-dkms and nvidia-580xx-utils from the AUR by hand."
    local p old; old="$(pacman -Qq nvidia nvidia-dkms nvidia-open nvidia-open-dkms nvidia-utils 2>/dev/null || true)"
    for p in $old; do warn "Removing $p (590+ drivers do not support Volta)"; sudo pacman -Rdd --noconfirm "$p"; done
    sudo pacman -S --needed --noconfirm linux-headers dkms
    "$helper" -S --needed --noconfirm nvidia-580xx-dkms nvidia-580xx-utils
    if pacman -Q vulkan-nouveau >/dev/null 2>&1; then warn "Removing vulkan-nouveau (it would add a second, slower V100 device)"; sudo pacman -R --noconfirm vulkan-nouveau; fi
    ok "Driver installed. Reboot, then run: ./25-dual-gpu.sh setup"; exit 0
  fi
  die "Install the Volta-capable driver (580 series), reboot, then re-run:
       ./25-dual-gpu.sh setup --install-driver        (uses ${helper:-paru/yay}: nvidia-580xx-dkms + nvidia-580xx-utils from the AUR)"
}

do_setup() {
  [[ -x "$LLAMA_BIN" ]] || die "llama-server not built yet: run ./20-build-llama.sh first."
  grep -q -- '--list-devices' <<<"$("$LLAMA_BIN" --help 2>&1 || true)" || die "This llama.cpp build is too old for device selection: ./80-update.sh apply llama"
  nvidia_check
  pacman -Q vulkan-nouveau >/dev/null 2>&1 && warn "vulkan-nouveau is installed: it can show the V100 twice. Remove it: sudo pacman -R vulkan-nouveau"

  log "Devices llama.cpp can use"
  local devs; devs="$(list_devices)"
  [[ -n "$devs" ]] || die "llama-server lists no Vulkan devices. Check: vulkaninfo --summary"
  sed 's/^/     /; s/|/  /g; s/$/ MiB/' <<<"$devs"
  local amd nv
  amd="$(grep -iE '\|.*(vega|mi25|radv|amd|radeon)' <<<"$devs" | head -n1)"
  nv="$(grep -iE '\|.*(nvidia|tesla|v100|quadro|geforce)' <<<"$devs" | grep -viE 'nvk|nouveau' | head -n1)"
  [[ -n "$amd" ]] || die "The MI25 is not among the Vulkan devices above (is vulkan-radeon installed and the user in the render group?)."
  [[ -n "$nv" ]] || die "The NVIDIA card is not among the Vulkan devices above. Check: vulkaninfo --summary  (needs nvidia-580xx-utils, which ships its Vulkan driver)."

  # V100 first: it is the faster card. The split follows VRAM unless --split is given (same order: NVIDIA, AMD).
  local nv_id amd_id nv_mib amd_mib split
  IFS='|' read -r nv_id _ nv_mib <<<"$nv"; IFS='|' read -r amd_id _ amd_mib <<<"$amd"
  split="${SPLIT:-$nv_mib,$amd_mib}"
  [[ "$split" =~ ^[0-9.]+,[0-9.]+$ ]] || die "--split must look like 3,2 (NVIDIA share first, then MI25)."
  local total_gb=$(( (nv_mib + amd_mib) / 1024 ))

  upsert_local GPU_DEVICES "$nv_id,$amd_id"
  upsert_local TENSOR_SPLIT "$split"
  upsert_local GPU_VRAM_GB "$total_gb"
  grep -q '^VK_DEVICE=' "$LOCAL" && { drop_local VK_DEVICE; warn "Removed VK_DEVICE from config.local.env (GPU_DEVICES replaces it)."; }
  ok "Devices $nv_id (NVIDIA) + $amd_id (MI25), split $split, ~${total_gb} GB VRAM"

  ./30-install-service.sh
  ./99-verify.sh || warn "Verify failed: see 'journalctl -u ${SERVICE_NAME} -n 80'. Undo with ./25-dual-gpu.sh off"
  echo
  echo "     Models that now fit fully on the GPUs (no RAM offload is tried first):"
  echo "       ./35-switch-model.sh qwen36-35b-a3b      # 22 GB"
  echo "       ./35-switch-model.sh inkling2-mini       # 17.6 GB"
  echo "     Fan/power scripts (50/55) still only manage the MI25; the V100 needs its own airflow (it is passive too)."
}

do_status() {
  log "Configured"
  echo "     GPU_DEVICES=${GPU_DEVICES:-<default>}  TENSOR_SPLIT=${TENSOR_SPLIT:-<none>}  GPU_VRAM_GB=${GPU_VRAM_GB}"
  log "Devices"
  if [[ -x "$LLAMA_BIN" ]]; then list_devices | sed 's/^/     /; s/|/  /g; s/$/ MiB/'; fi
  log "VRAM"
  for d in /sys/class/drm/card[0-9]*/device; do
    [[ "$(cat "$d/vendor" 2>/dev/null)" == 0x1002 ]] || continue
    local u t; u="$(cat "$d/mem_info_vram_used" 2>/dev/null || echo 0)"; t="$(cat "$d/mem_info_vram_total" 2>/dev/null || echo 0)"
    ((t > 0)) && printf '     MI25: %d / %d MiB\n' $((u >> 20)) $((t >> 20))
  done
  command -v nvidia-smi >/dev/null && nvidia-smi --query-gpu=name,memory.used,memory.total,temperature.gpu --format=csv,noheader | sed 's/^/     /'
  return 0
}

do_off() {
  drop_local GPU_DEVICES; drop_local TENSOR_SPLIT; drop_local GPU_VRAM_GB
  ok "Back to one card (config.env defaults)."
  ./30-install-service.sh
}

SPLIT="" INSTALL_DRIVER=0 cmd="${1:-status}"; shift || true
while (($#)); do
  case "$1" in
    --split) SPLIT="$2"; shift 2 ;;
    --install-driver) INSTALL_DRIVER=1; shift ;;
    *) die "unknown option $1" ;;
  esac
done
case "$cmd" in
  setup) do_setup ;;
  status) do_status ;;
  off) do_off ;;
  -h|--help|help) sed -n '2,16p' "$0" ;;
  *) die "usage: $0 setup|status|off" ;;
esac
