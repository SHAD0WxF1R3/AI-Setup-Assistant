#!/usr/bin/env bash
# OPTIONAL: install the temperature-driven fan curve as a boot service.
# Requires the fan to be plugged into the MI25's own fan header AND the WX 9100 VBIOS.
source "$(dirname "$0")/lib.sh"
require_user

log "Dry run first (reads sensors, changes nothing)"
"$ROOT_DIR/tools/mi25-fan-control" --dry-run \
  || die "Card fan control not available. If the fan is on a motherboard header, use 'fancontrol' (pwmconfig) with the amdgpu temperature as its source."

sudo install -m 0755 "$ROOT_DIR/tools/mi25-fan-control" /usr/local/bin/mi25-fan-control
sudo tee /etc/systemd/system/mi25-fan-control.service >/dev/null <<EOF
[Unit]
Description=MI25 temperature-driven fan curve

[Service]
Environment="FAN_CURVE=${FAN_CURVE}"
Environment=FAN_MIN_PCT=${FAN_MIN_PCT}
ExecStart=/usr/local/bin/mi25-fan-control
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable mi25-fan-control.service
sudo systemctl restart mi25-fan-control.service
ok "Fan curve active: ${FAN_CURVE} (hotspot °C:fan %), floor ${FAN_MIN_PCT}%"
echo "     Watch it:  journalctl -u mi25-fan-control -f"
echo "     If the service stops for any reason the card returns to its own automatic fan profile."
