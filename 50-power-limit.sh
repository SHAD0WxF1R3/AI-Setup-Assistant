#!/usr/bin/env bash
# OPTIONAL: apply a power cap at every boot. Reduces heat/noise; set POWER_CAP_WATTS in config.env.
source "$(dirname "$0")/lib.sh"
require_user

sudo install -m 0755 "$ROOT_DIR/tools/mi25-power-cap" /usr/local/bin/mi25-power-cap
sudo tee /etc/systemd/system/mi25-power-cap.service >/dev/null <<EOF
[Unit]
Description=Apply MI25 power cap
After=multi-user.target
Before=${SERVICE_NAME}.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/mi25-power-cap ${POWER_CAP_WATTS}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now mi25-power-cap.service
ok "Power cap ${POWER_CAP_WATTS} W active and persistent"
