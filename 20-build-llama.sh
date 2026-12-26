#!/usr/bin/env bash
# Clones and builds llama.cpp (llama-server, llama-bench, llama-cli) for the selected backend.
source "$(dirname "$0")/lib.sh"
require_user

mkdir -p "$SRC_DIR"
if [[ -d "$LLAMA_DIR/.git" ]]; then
  log "Updating llama.cpp"
  git -C "$LLAMA_DIR" fetch --tags --prune origin
else
  log "Cloning llama.cpp"
  git clone https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
fi
git -C "$LLAMA_DIR" checkout "$LLAMA_REF"
# Fast-forward only when LLAMA_REF is a branch; harmless failure for tags/commits.
git -C "$LLAMA_DIR" merge --ff-only "origin/$LLAMA_REF" 2>/dev/null || true
log "Building commit $(git -C "$LLAMA_DIR" rev-parse --short HEAD) with backend: $BACKEND"

cmake_args=(-S "$LLAMA_DIR" -B "$LLAMA_DIR/build" -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF      # one self-contained llama-server binary
  -DLLAMA_CURL=OFF)            # model download is handled by 30-install-service.sh

case "$BACKEND" in
  vulkan)
    have glslc || die "glslc not found; run ./10-install-system.sh first."
    cmake_args+=(-DGGML_VULKAN=ON)
    ;;
  hip)
    [[ -x /opt/rocm/bin/hipconfig ]] || die "ROCm not installed; run ./10-install-system.sh with BACKEND=hip."
    export HIPCXX="$(/opt/rocm/bin/hipconfig -l)/clang"
    export HIP_PATH="$(/opt/rocm/bin/hipconfig -R)"
    # Both spellings, since llama.cpp has used each over time. Unused ones only warn.
    cmake_args+=(-DGGML_HIP=ON -DGPU_TARGETS="$GFX_TARGET" -DAMDGPU_TARGETS="$GFX_TARGET")
    ;;
  *) die "BACKEND must be 'vulkan' or 'hip' (got '$BACKEND')" ;;
esac

# Always start from a clean cache so switching backends does not reuse stale options.
rm -rf "$LLAMA_DIR/build"
cmake "${cmake_args[@]}"
cmake --build "$LLAMA_DIR/build" -j"$(nproc)" --target llama-server llama-bench llama-cli

[[ -x "$LLAMA_BIN" ]] || die "Build finished but $LLAMA_BIN is missing."
ok "Built $LLAMA_BIN"

log "Devices llama.cpp can see"
if [[ -n "$VK_DEVICE" ]]; then export GGML_VK_VISIBLE_DEVICES="$VK_DEVICE"; fi
sg render -c "$LLAMA_BIN --list-devices" 2>&1 | sed 's/^/     /' || warn "--list-devices failed (needs render group; re-login and retry)"
