#!/usr/bin/env bash
# Read-only checks. Safe to run before or after installing. Exits non-zero only on blockers.
# Detection reads /sys directly (vendor/device/class/driver/resource), not lspci text, so it
# does not depend on pci.ids names or output formatting. Set SYSFS_ROOT to test against a fake tree.
source "$(dirname "$0")/lib.sh"
require_user

SYS="${SYSFS_ROOT:-/sys}"
LOG_FILE="$ROOT_DIR/preflight-amdgpu.log"
blockers=0
block() { warn "BLOCKER: $*"; blockers=$((blockers + 1)); }

# Vega 10 (gfx900) PCI device IDs live in 0x6860-0x687f (MI25, WX 9100, Vega FE, V340, ...).
is_vega10() { local d="${1#0x}"; d="${d,,}"; [[ "$d" =~ ^68[67][0-9a-f]$ ]]; }
human() { local b=$1; if ((b >= 1 << 30)); then echo "$((b >> 30)) GiB"; elif ((b >= 1 << 20)); then echo "$((b >> 20)) MiB"; else echo "${b} B"; fi; }

log "Distro / tooling"
require_arch
ok "pacman present ($(. /etc/os-release && echo "${PRETTY_NAME:-unknown}"))"
sudo -n true 2>/dev/null || warn "sudo will prompt for a password during install steps"

# --- PCI scan ------------------------------------------------------------------
log "GPU presence (scanning $SYS/bus/pci/devices)"
amd_gpus=() vega=()
for dev in "$SYS"/bus/pci/devices/*; do
  [[ -r "$dev/vendor" && -r "$dev/class" && -r "$dev/device" ]] || continue
  [[ "$(<"$dev/vendor")" == "0x1002" ]] || continue
  case "$(<"$dev/class")" in 0x03* | 0x12*) ;; *) continue ;; esac   # display / 3D / accelerator
  amd_gpus+=("$dev")
  if is_vega10 "$(<"$dev/device")"; then vega+=("$dev"); fi
done

describe() {   # describe <devdir>
  local dev="$1" addr drv="none" name=""
  addr="${dev##*/}"
  if [[ -L "$dev/driver" ]]; then drv="$(basename "$(readlink "$dev/driver")")"; fi
  if have lspci; then name="$(lspci -s "$addr" -nn 2>/dev/null | cut -d' ' -f2- || true)"; fi
  echo "     $addr  id=1002:$(<"$dev/device" sed 's/^0x//')  class=$(<"$dev/class")  driver=$drv"
  [[ -n "$name" ]] && echo "       $name"
  return 0
}

if ((${#amd_gpus[@]} == 0)); then
  echo "     Display/accelerator devices the OS can see:"
  if have lspci; then lspci -nn | grep -iE 'vga|display|3d|processing accel' | sed 's/^/       /' || echo "       (none)"; fi
  block "No AMD GPU on the PCI bus at all. The OS cannot see the card, so this is below the driver:
       reseat it, check ALL power cables (and that the slot/riser is powered), and in BIOS enable
       'Above 4G Decoding' (+ Resizable BAR), disable CSM. Try another slot if you have one."
else
  for d in "${amd_gpus[@]}"; do describe "$d"; done
  if ((${#vega[@]} == 0)); then
    warn "AMD GPU(s) present, but none with a Vega 10 ID (0x6860-0x687f). If one of the above is your"
    warn "card, send me its id= value so I can add it. Continuing; this is not treated as a blocker."
  fi
fi

# --- Per-card checks (Vega 10 only) ----------------------------------------------
firmware_ok=0
if compgen -G "/usr/lib/firmware/amdgpu/vega10_*" >/dev/null; then firmware_ok=1; fi
driver_failed=0

for dev in "${vega[@]}"; do
  addr="${dev##*/}"
  log "Vega 10 card at $addr"
  ok "visible on the PCI bus"

  # BAR0 = VRAM aperture. 16 GiB means large-BAR is on; 256 MiB means it is not; 0 = never assigned.
  bar0=0
  if [[ -r "$dev/resource" ]]; then
    read -r rstart rend _ <"$dev/resource" || true
    if ((rend > rstart)); then bar0=$((rend - rstart + 1)); fi
  fi
  echo "     BAR0 size: $(human "$bar0")"
  if ((bar0 == 0)); then
    warn "BAR0 was never assigned. Enable 'Above 4G Decoding' / Resizable BAR, disable CSM; try kernel param pci=realloc."
  elif ((bar0 < (8 << 30))); then
    warn "Small BAR ($(human "$bar0")). Works for some things but enable Above 4G Decoding + Resizable BAR for the full 16 GiB."
  else
    ok "large BAR mapped"
  fi

  drv="none"
  if [[ -L "$dev/driver" ]]; then drv="$(basename "$(readlink "$dev/driver")")"; fi
  if [[ "$drv" == "amdgpu" ]]; then
    ok "driver amdgpu is bound"
  else
    driver_failed=1
    warn "driver bound: '$drv' (expected amdgpu)"
  fi
done

if ((${#vega[@]} > 0)); then
  if ((firmware_ok)); then ok "Vega 10 firmware present in /usr/lib/firmware/amdgpu"; else
    warn "No vega10_* firmware in /usr/lib/firmware/amdgpu. ./10-install-system.sh installs linux-firmware; reboot after."
  fi
fi

# --- Kernel log: amdgpu errors ---------------------------------------------------
log "Kernel log (amdgpu)"
klog=""
hard_err=0   # log shows a failure that installing firmware will not fix
for cmd in "dmesg" "journalctl -k -b --no-pager"; do
  klog="$($cmd 2>/dev/null || true)"
  [[ -n "$klog" ]] && break
done
if [[ -z "$klog" && -t 0 ]]; then
  echo "     (kernel log is root-only here; asking sudo once)"
  klog="$(sudo dmesg 2>/dev/null || true)"
fi

if [[ -z "$klog" ]]; then
  warn "Could not read the kernel log. Run: sudo dmesg | grep -iE 'amdgpu|BAR |firmware' > $LOG_FILE"
else
  grep -iE 'amdgpu|\[drm|vega10|BAR [0-9]|can.t assign|no space for|realloc' <<<"$klog" >"$LOG_FILE" || true
  echo "     full amdgpu-related log saved to: $LOG_FILE ($(wc -l <"$LOG_FILE") lines)"
  # 'Invalid PCI ROM header signature' appears on healthy boots too, so it is excluded.
  errs="$(grep -iE 'error|fail|can.t|cannot|unable|timed out|timeout|fatal|no space for' "$LOG_FILE" | grep -viE 'Invalid PCI ROM header' || true)"
  if [[ -z "$errs" ]]; then
    ok "no amdgpu error lines found"
  else
    warn "amdgpu error lines (first 15):"
    head -n 15 <<<"$errs" | sed 's/^/       /'
    # Targeted hints for the failures that are common with MI25/gfx900 cards
    if grep -qiE 'firmware|vega10_.*\.bin|Direct firmware load' <<<"$errs"; then
      echo "     hint: missing/unloadable GPU firmware -> sudo pacman -S linux-firmware, then reboot."
    fi
    if grep -qiE "can.t assign|no space for|failed to assign|BAR [0-9]+.*(fail|error)" <<<"$errs"; then
      echo "     hint: PCI resource/BAR problem -> BIOS Above 4G Decoding + Resizable BAR on, CSM off; try pci=realloc."
    fi
    if grep -qiE "can.t assign|no space for|failed to assign|Unable to locate a BIOS ROM|get_atom_bios|Fatal error during GPU init" <<<"$errs"; then hard_err=1; fi
    if grep -qiE 'Unable to locate a BIOS ROM|get_atom_bios|VBIOS' <<<"$errs"; then
      echo "     hint: driver cannot read the card's VBIOS -> a flash that did not take, or UEFI/CSM mismatch."
    fi
  fi
fi

cmdline="$(cat /proc/cmdline 2>/dev/null || true)"
if grep -qiE 'nomodeset|modprobe\.blacklist=[^ ]*amdgpu|amdgpu\.[a-z_]*=0\b' <<<"$cmdline"; then
  warn "kernel cmdline may disable amdgpu: $cmdline"
fi

# Driver unbound is a blocker when firmware is already there, or the log shows a failure firmware cannot fix.
# (Unbound + missing firmware + no other errors is just a fresh install; 10-install-system.sh fixes that.)
if ((driver_failed && (firmware_ok || hard_err))); then
  block "Card is on the bus but amdgpu did not bind (see log lines above and $LOG_FILE). Send me that file."
fi

# --- Remaining checks --------------------------------------------------------------
log "Kernel driver"
mods="$(lsmod || true)"
if grep -q '^amdgpu' <<<"$mods"; then ok "amdgpu module loaded"; else
  warn "amdgpu module not loaded"
fi
[[ -e /dev/kfd ]] && ok "/dev/kfd present (ROCm/HIP usable)" || warn "/dev/kfd missing (only matters for BACKEND=hip)"
if [[ -d /dev/dri ]]; then echo "     dri: $(ls /dev/dri | tr '\n' ' ')"; fi

log "User groups"
groups_now=" $(id -nG) "
for g in render video; do
  if [[ "$groups_now" == *" $g "* ]]; then ok "in group $g"; else warn "not in group $g (10-install-system.sh adds you; log out/in afterwards)"; fi
done

log "Vulkan"
if have vulkaninfo; then
  vk="$(vulkaninfo --summary 2>/dev/null || true)"
  grep -E 'deviceName|driverName|deviceType' <<<"$vk" || warn "vulkaninfo returned no devices"
  if ! grep -qiE 'AMD|RADV|Radeon' <<<"$vk"; then warn "Vulkan does not list an AMD device yet"; fi
else
  warn "vulkaninfo not installed yet"
fi

log "Resources"
mem_gb=$(awk '/MemTotal/ {printf "%d", $2/1048576}' /proc/meminfo)
free_gb=$(df -BG --output=avail "$HOME" | tail -n1 | tr -dc '0-9')
echo "     RAM: ${mem_gb} GB, free disk in \$HOME: ${free_gb} GB"
((mem_gb >= 16)) || warn "Under 16 GB system RAM; model loading and the build may be tight."
((free_gb >= 30)) || warn "Under 30 GB free disk; models plus the llama.cpp build need room."

log "Thermals reminder"
echo "     The MI25 is passive (rated up to ~300 W; its stock limit is reported as 220 W, 170 W with the WX 9100 VBIOS). It needs a high-static-pressure fan or blower"
echo "     pushing air through the heatsink, or it will thermal-throttle or shut down."

if ((blockers > 0)); then die "$blockers blocker(s) above."; fi
ok "Preflight finished with no blockers"
