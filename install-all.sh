#!/usr/bin/env bash
# Runs the whole pipeline. Usage: ./install-all.sh [--skip-hermes] [--power] [--container]
# --container: inside a Proxmox LXC. Skips the PCI/driver preflight and power limits (those belong to the host).
source "$(dirname "$0")/lib.sh"
require_user

skip_hermes=0 power=0 container=0
for a in "$@"; do
  case "$a" in
    --skip-hermes) skip_hermes=1 ;;
    --power) power=1 ;;
    --container) container=1 ;;
    -h|--help) sed -n '2,3p' "$0"; exit 0 ;;
    *) die "unknown option: $a" ;;
  esac
done

cd "$ROOT_DIR"
if ((container)); then
  ((power)) && { warn "--power ignored in a container: run 50-power-limit.sh / 55-fan-control.sh on the Proxmox host"; power=0; }
  if compgen -G "/dev/dri/renderD*" >/dev/null; then ok "GPU render node passed in: $(ls /dev/dri | tr '\n' ' ')"; else warn "No GPU in this container: llama.cpp will run on the CPU only"; fi
else
  ./00-preflight.sh
fi
./10-install-system.sh
((power)) && ./50-power-limit.sh
./20-build-llama.sh
./30-install-service.sh
((skip_hermes)) || ./40-install-hermes.sh
./99-verify.sh
ok "All done. Run 'hermes' to start."
