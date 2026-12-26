#!/usr/bin/env bash
# Installs drivers (Mesa RADV Vulkan, firmware) and build dependencies. ROCm only if BACKEND=hip.
source "$(dirname "$0")/lib.sh"
require_user
require_arch

PKGS=(
  base-devel git cmake ninja curl jq pciutils lm_sensors python
  linux-firmware
  mesa vulkan-radeon vulkan-icd-loader vulkan-headers vulkan-tools
  shaderc spirv-headers          # glslc + headers for the ggml Vulkan shaders
  radeontop nvtop                # monitoring
)
if [[ "$BACKEND" == "hip" ]]; then
  # Arch's ROCm 6.x packages are built with gfx900 enabled (per the Arch wiki MI25 page).
  PKGS+=(rocm-hip-sdk rocm-hip-runtime rocminfo rocm-smi-lib)
fi

log "Installing packages (${#PKGS[@]})"
sudo pacman -Sy --needed --noconfirm "${PKGS[@]}"

log "Adding $USER to render and video groups"
sudo usermod -aG render,video "$USER"

if [[ "$BACKEND" == "hip" ]]; then
  log "Checking ROCm sees the MI25"
  if [[ -x /opt/rocm/bin/rocminfo ]]; then
    # Capture first: 'cmd | grep -q' under pipefail can report a false "not found" via SIGPIPE.
    rocm_out="$(sg render -c "/opt/rocm/bin/rocminfo" 2>/dev/null || true)"
    if grep -q "$GFX_TARGET" <<<"$rocm_out"; then
      ok "rocminfo reports $GFX_TARGET"
    else
      warn "rocminfo does not list $GFX_TARGET. Reboot, then re-run; if still missing, use BACKEND=vulkan."
    fi
  fi
fi

log "Checking Vulkan sees the card"
vk_out="$(sg render -c "vulkaninfo --summary" 2>/dev/null || true)"
if grep -qiE 'vega|MI25|radeon|AMD|RADV' <<<"$vk_out"; then
  ok "Vulkan lists an AMD device"
else
  warn "No AMD Vulkan device yet. If amdgpu was not loaded before, reboot and run ./00-preflight.sh."
fi

cat <<'EOF'

Done. Log out and back in (or reboot) so the new group membership applies to your shell.
The systemd service gets the groups on its own, so you can continue with ./20-build-llama.sh now.
EOF
