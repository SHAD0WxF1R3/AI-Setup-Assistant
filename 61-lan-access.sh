#!/usr/bin/env bash
# Make Open WebUI (and only Open WebUI) reachable from other machines on your LAN.
# llama-server (8080), the Hermes API (8642) and the dashboard (9119) stay on localhost.
#
#   ./61-lan-access.sh                   # bind to this machine's LAN IP (default)
#   ./61-lan-access.sh --bind 0.0.0.0    # all interfaces
#   ./61-lan-access.sh --bind 127.0.0.1  # back to localhost only (SSH tunnel access)
#   ./61-lan-access.sh --check           # just report what is listening and reachable
source "$(dirname "$0")/lib.sh"
require_user
WEBUI_PORT="${WEBUI_PORT:-3000}"

bind="" check_only=0
while (($#)); do
  case "$1" in
    --bind) bind="${2:?--bind needs an address}"; shift 2 ;;
    --check) check_only=1; shift ;;
    -h | --help) sed -n '2,9p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

have docker || die "Docker not installed. Run ./60-hermes-frontends.sh openwebui first."
sudo docker inspect open-webui >/dev/null 2>&1 || die "No open-webui container. Run ./60-hermes-frontends.sh openwebui first."

# Primary LAN address and its subnet (used for the firewall rule)
route="$(ip -4 route get 1.1.1.1 2>/dev/null || true)"
lan_ip="$(awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}' <<<"$route")"
[[ -n "$lan_ip" ]] || die "Could not determine this machine's LAN IP (is the network up?)."
ip_cidr="$(ip -4 -o addr show 2>/dev/null | awk -v ip="$lan_ip" '$4 ~ "^" ip "/" {print $4; exit}')"
subnet=""
if [[ -n "$ip_cidr" ]]; then subnet="$(python3 -I -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$ip_cidr")"; fi

probe_ip="$lan_ip"
report() {
  local listen addrs
  listen="$(ss -ltnH 2>/dev/null || true)"
  addrs="$(awk -v p=":${WEBUI_PORT}" '$4 ~ p"$" {print $4}' <<<"$listen" | sort -u | tr '\n' ' ')"
  echo "     Open WebUI listening on: ${addrs:-nothing on port ${WEBUI_PORT}}"
  for other in 8080 8642 9119; do
    a="$(awk -v p=":${other}" '$4 ~ p"$" {print $4}' <<<"$listen" | sort -u | tr '\n' ' ')"
    [[ -n "$a" ]] && echo "     port ${other}: ${a}$([[ "$a" == *"0.0.0.0"* || "$a" == *"*"* || "$a" == *"[::]"* ]] && echo ' <-- reachable from the network, not just localhost')"
  done
  if curl -fsS -m 5 "http://${probe_ip}:${WEBUI_PORT}/health" >/dev/null 2>&1; then
    ok "http://${probe_ip}:${WEBUI_PORT} answers"
  else
    warn "http://${probe_ip}:${WEBUI_PORT} does not answer yet (it can take a minute after a restart)"
  fi
}

if ((check_only)); then log "Current state"; report; exit 0; fi

bind="${bind:-$lan_ip}"
[[ "$bind" == "127.0.0.1" ]] && probe_ip="127.0.0.1"
log "Restarting Open WebUI bound to ${bind}:${WEBUI_PORT} (data volume and accounts are kept)"
OPENWEBUI_BIND="$bind" "$ROOT_DIR/60-hermes-frontends.sh" webui-container

log "Verifying"
for _ in $(seq 1 30); do curl -fsS -m 3 "http://${probe_ip}:${WEBUI_PORT}/health" >/dev/null 2>&1 && break; sleep 2; done
report
if [[ "$bind" == "127.0.0.1" ]]; then
  cat <<EOF

Open WebUI is now localhost-only. From your workstation use an SSH tunnel:
    ssh -L ${WEBUI_PORT}:127.0.0.1:${WEBUI_PORT} ${USER}@${lan_ip}      then open http://localhost:${WEBUI_PORT}
If you added a firewall rule earlier, remove it:  sudo ufw status numbered   then   sudo ufw delete <number>
EOF
  exit 0
fi
listen_now="$(ss -ltnH 2>/dev/null || true)"
local_addrs="$(awk -v p=":${WEBUI_PORT}" '$4 ~ p"$" {print $4}' <<<"$listen_now")"
if [[ "$bind" != "0.0.0.0" ]] && grep -qE '^(0\.0\.0\.0|\*|\[::\]):' <<<"$local_addrs"; then
  warn "It is still listening on all interfaces: this Open WebUI build ignores HOST. Use the firewall rule below."
fi

# --- Firewall ------------------------------------------------------------------
log "Firewall"
ufw_status=""
if have ufw; then ufw_status="$(sudo ufw status 2>/dev/null || true)"; fi   # captured first: pipe + grep -q + pipefail can false-negative
if grep -q '^Status: active' <<<"$ufw_status"; then
  if [[ -n "$subnet" && "$bind" != "127.0.0.1" ]]; then
    sudo ufw allow from "$subnet" to any port "$WEBUI_PORT" proto tcp comment 'Open WebUI (LAN only)' >/dev/null
    ok "ufw: allowed ${subnet} -> tcp/${WEBUI_PORT}"
  fi
else
  warn "No active firewall detected (Arch ships none). Anything that can reach this box can reach port ${WEBUI_PORT}."
  cat <<EOF
     If you want one, this order will not lock you out of SSH (run it from a machine inside ${subnet:-your LAN}):
         sudo pacman -S --needed ufw
         sudo ufw allow from ${subnet:-<LAN-CIDR>} to any port 22 proto tcp
         sudo ufw allow from ${subnet:-<LAN-CIDR>} to any port ${WEBUI_PORT} proto tcp
         sudo ufw default deny incoming
         sudo ufw enable
EOF
fi

cat <<EOF

From your workstation:  http://${lan_ip}:${WEBUI_PORT}     (or http://$(hostname):${WEBUI_PORT} if your router resolves names)
Do these now:
  1. Open Admin Settings -> General and turn OFF new sign-ups. The ENABLE_SIGNUP env var only applies on
     first launch; after that the saved setting wins.
  2. Give this machine a DHCP reservation in your router so the address never changes.
  3. The login is a password over plain HTTP. Fine on a trusted home LAN; for more, put a TLS reverse proxy
     in front, or keep --bind 127.0.0.1 and use an SSH tunnel. (Browsers also only allow the microphone on
     HTTPS or localhost.)
Anyone logged in can make the agent run commands on THIS machine. Use a strong admin password.
EOF
