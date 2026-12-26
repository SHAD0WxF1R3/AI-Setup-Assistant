#!/usr/bin/env bash
# Run on the PROXMOX HOST as root. Creates an Arch Linux LXC for the assistant stack.
#
#   ./create-lxc.sh [--id 210] [--mem-gb 256] [--gpu] [--node auto|0|1] [--storage local-lvm]
#                   [--disk-gb 64] [--models /tank/models] [--bridge vmbr0] [--user youruser] [--dry-run]
#
# What it sets up:
#   - unprivileged container, nesting+keyctl (Docker for Firecrawl / Open WebUI), no swap, starts on boot
#   - memory: --mem-gb (default 256 GB)
#   - CPUs pinned to ONE socket (NUMA node). With --gpu, the socket the card is attached to.
#     Memory is not restricted, but Linux allocates on the node a process runs on, so weights land on that socket's RAM.
#   - a host folder bind-mounted at /srv/models so 150-230 GB downloads survive rebuilding the container
#   - --gpu: passes the MI25's render node (/dev/dri/renderD*) into the container. Optional: without it everything runs on the CPU.
#   - creates your user with sudo and lingering (Hermes runs as a user service)
# After it finishes it prints the commands to copy the bundle in and run the installer.
set -euo pipefail

ID=210 MEM_GB=256 GPU=0 NODE=auto STORAGE=local-lvm DISK_GB=64 MODELS=/var/lib/ai-models BRIDGE=vmbr0 USERNAME="" DRY=0
while (($#)); do
  case "$1" in
    --id) ID="$2"; shift 2 ;;
    --mem-gb) MEM_GB="$2"; shift 2 ;;
    --gpu) GPU=1; shift ;;
    --node) NODE="$2"; shift 2 ;;
    --storage) STORAGE="$2"; shift 2 ;;
    --disk-gb) DISK_GB="$2"; shift 2 ;;
    --models) MODELS="$2"; shift 2 ;;
    --bridge) BRIDGE="$2"; shift 2 ;;
    --user) USERNAME="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ok\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33mwarn\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31mfail\033[0m  %s\n' "$*" >&2; exit 1; }
run()  { if ((DRY)); then echo "     [dry-run] $*"; else "$@"; fi; }

((EUID == 0)) || die "Run as root on the Proxmox host."
command -v pct >/dev/null || die "pct not found: this must run on the Proxmox host, not inside a guest."
[[ "$ID" =~ ^[0-9]+$ ]] || die "--id must be a number"
pct status "$ID" >/dev/null 2>&1 && die "Container $ID already exists. Pick another --id."
[[ -n "$USERNAME" ]] || die "--user is required: the Linux user to create in the container (e.g. --user youruser)."
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "--user must be a plain Linux user name"

# --- memory sanity ------------------------------------------------------------------------------------
host_gb=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)
((MEM_GB <= host_gb - 16)) || die "--mem-gb ${MEM_GB} leaves under 16 GB for the host (it has ${host_gb} GB)."
ok "Host RAM ${host_gb} GB; container gets ${MEM_GB} GB"

# --- GPU ------------------------------------------------------------------------------------------------
render="" card="" gpu_node=-1
if ((GPU)); then
  for d in /sys/class/drm/renderD*; do
    dev="$d/device"
    [[ "$(cat "$dev/vendor" 2>/dev/null)" == 0x1002 && "$(cat "$dev/device" 2>/dev/null)" =~ ^0x68[67][0-9a-f]$ ]] || continue
    render="/dev/dri/$(basename "$d")"
    card="/dev/dri/$(basename "$(ls -d "$dev"/drm/card* | head -n1)")"
    gpu_node="$(cat "$dev/numa_node" 2>/dev/null || echo -1)"
    break
  done
  [[ -n "$render" ]] || die "No Vega 10 render node on the host. Is amdgpu loaded (lsmod | grep amdgpu) and the card NOT bound to vfio-pci?"
  ok "GPU: $render ($card), PCIe on NUMA node ${gpu_node}"
  pvever="$(pveversion | sed -E 's#^pve-manager/([0-9]+)\.([0-9]+).*#\1 \2#')"
  read -r maj min <<<"$pvever"
  ((maj > 8 || (maj == 8 && min >= 1))) || die "Device passthrough (devN) needs Proxmox VE 8.1+; you have $(pveversion)."
fi

# --- NUMA node / CPU pinning ------------------------------------------------------------------------------
nodes=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)
if [[ "$NODE" == auto ]]; then NODE=0; ((gpu_node >= 0)) && NODE=$gpu_node; fi
cpus="$(cat /sys/devices/system/node/node"$NODE"/cpulist 2>/dev/null)" || die "NUMA node $NODE does not exist (host has $nodes)."
node_gb=$(awk '/MemTotal/{print int($4/1048576)}' /sys/devices/system/node/node"$NODE"/meminfo)
ok "Pinning to NUMA node $NODE: CPUs $cpus, ${node_gb} GB local RAM (host has $nodes nodes)"
((MEM_GB <= node_gb)) || warn "Container RAM (${MEM_GB} GB) is more than node $NODE's local RAM (${node_gb} GB): the overflow lands on the other socket and is slower. Model + cache under ~$((node_gb - 20)) GB stays local."

# --- storage: --storage is a Proxmox storage ID (Datacenter > Storage), which is not always the ZFS pool name ---
storage_ids() { pvesm status 2>/dev/null | awk 'NR>1{printf "%s%s(%s)", s, $1, $2; s=", "}'; }
storage_content() { awk -v id="$1" '$1 ~ /:$/ {cur=$2} cur==id && $1=="content" {print $2}' /etc/pve/storage.cfg 2>/dev/null; }
check_storage() { # $1 = content type the guest disk needs: rootdir (LXC) or images (VM)
  local need="$1" sid have
  if pvesm status --storage "$STORAGE" >/dev/null 2>&1; then
    if ! pvesm status --content "$need" 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$STORAGE"; then
      have="$(storage_content "$STORAGE")"
      die "Storage '$STORAGE' exists but does not allow '$need' disks (content: ${have:-unknown}). Fix: pvesm set $STORAGE --content ${have:+$have,}$need"
    fi
    ok "Storage '$STORAGE' accepts $need disks"; return 0
  fi
  # Defined in storage.cfg but not usable here: disabled, limited to other nodes, or not active.
  if awk -v id="$STORAGE" '$1 ~ /:$/ && $2==id {f=1} END{exit !f}' /etc/pve/storage.cfg 2>/dev/null; then
    local blk; blk="$(awk -v id="$STORAGE" '$1 ~ /:$/ {cur=$2} cur==id' /etc/pve/storage.cfg)"
    die "Storage '$STORAGE' is defined but not available on this node ($(hostname)). Its settings:
$(sed 's/^/       /' <<<"$blk")
     Look for 'disable' or a 'nodes' list without this node (Datacenter > Storage > $STORAGE > Edit: Nodes / Enable), and check: pvesm status --storage $STORAGE"
  fi
  # Not a storage ID. Is it a ZFS pool (or dataset) that Proxmox knows under another ID, or not at all?
  sid="$(awk -v p="$STORAGE" '$1=="zfspool:" {cur=$2} cur!="" && $1=="pool" && $2==p {print cur; exit}' /etc/pve/storage.cfg 2>/dev/null)"
  [[ -n "$sid" ]] && die "ZFS pool '$STORAGE' is set up in Proxmox as storage ID '$sid'. Re-run with: --storage $sid"
  if command -v zfs >/dev/null && zfs list -H -o name "$STORAGE" >/dev/null 2>&1; then
    die "'$STORAGE' is a healthy ZFS pool/dataset, but it is not added as Proxmox storage, so Proxmox cannot put disks on it. Add it once:
       pvesm add zfspool $STORAGE --pool $STORAGE --content images,rootdir --sparse 1
     (or in the web UI: Datacenter > Storage > Add > ZFS), then re-run this script."
  fi
  die "No Proxmox storage called '$STORAGE'. Storage IDs on this host: $(storage_ids). Names are case-sensitive."
}
check_storage rootdir
if [[ "$MODELS" == /var/lib/ai-models ]] && command -v zfs >/dev/null && zfs list -H -o name "$STORAGE" >/dev/null 2>&1; then
  mp="$(zfs get -H -o value mountpoint "$STORAGE")"
  warn "Models will go to $MODELS on the host root disk. To keep them on $STORAGE use: --models ${mp}/ai-models"
fi

# --- template ---------------------------------------------------------------------------------------------
log "Finding the Arch Linux template"
run pveam update >/dev/null
tmpl="$(pveam available --section system | awk '/archlinux-base/{print $2}' | sort | tail -n1)"
[[ -n "$tmpl" ]] || die "No archlinux-base template listed by 'pveam available'."
if ! pveam list local 2>/dev/null | grep -q "$tmpl"; then run pveam download local "$tmpl"; fi
ok "Template $tmpl"

# --- models folder on the host ----------------------------------------------------------------------------
run mkdir -p "$MODELS"
run chown 101000:101000 "$MODELS"   # uid/gid 1000 inside an unprivileged container
free_gb=$(df -BG --output=avail "$(dirname "$MODELS")" | tail -n1 | tr -dc '0-9')
((free_gb >= 400)) || warn "Only ${free_gb} GB free under $MODELS. DeepSeek-V4-Flash is 155 GB, Qwen3.5-397B 170-230 GB; keeping two needs ~400 GB."

# --- create -----------------------------------------------------------------------------------------------
log "Creating container $ID"
run pct create "$ID" "local:vztmpl/$tmpl" \
  --hostname ai-assistant --ostype archlinux --unprivileged 1 \
  --features nesting=1,keyctl=1 \
  --memory $((MEM_GB * 1024)) --swap 0 \
  --rootfs "${STORAGE}:${DISK_GB}" \
  --net0 "name=eth0,bridge=${BRIDGE},ip=dhcp" \
  --mp0 "${MODELS},mp=/srv/models" \
  --onboot 1
if ((GPU)); then
  run pct set "$ID" --dev0 "${render},mode=0666" --dev1 "${card},mode=0666"
fi
conf=/etc/pve/lxc/${ID}.conf
if ((DRY)); then echo "     [dry-run] append 'lxc.cgroup2.cpuset.cpus: $cpus' to $conf"
else echo "lxc.cgroup2.cpuset.cpus: $cpus" >>"$conf"; fi
ok "Config written: $conf"

# --- bootstrap inside ---------------------------------------------------------------------------------------
log "Starting and bootstrapping (pacman keys, base tools, user '$USERNAME')"
run pct start "$ID"
((DRY)) || sleep 8
run pct exec "$ID" -- bash -euc "
  pacman-key --init >/dev/null && pacman-key --populate archlinux >/dev/null
  pacman -Syu --noconfirm --needed base-devel git sudo curl python numactl vulkan-tools >/dev/null
  for g in render video; do getent group \$g >/dev/null || groupadd -r \$g; done
  id -u $USERNAME >/dev/null 2>&1 || useradd -m -u 1000 -G wheel,render,video $USERNAME
  echo '%wheel ALL=(ALL:ALL) ALL' >/etc/sudoers.d/10-wheel; chmod 440 /etc/sudoers.d/10-wheel
  loginctl enable-linger $USERNAME || true
  chown $USERNAME: /srv/models
"
ok "Bootstrapped"

cat <<EOF

Next steps
  1. Set a password:            pct exec $ID -- passwd $USERNAME
  2. Copy the bundle in:        pct push $ID mi25-assistant.tar.gz /home/$USERNAME/mi25-assistant.tar.gz --user 1000 --group 1000
  3. Open a shell as the user:  pct enter $ID   then   su - $USERNAME
  4. Unpack (no sudo!) and point models at the shared folder:
       tar xzf mi25-assistant.tar.gz && cd mi25-assistant
       echo 'MODEL_DIR="/srv/models"' >> config.local.env
  5. Install:                   ./install-all.sh --container
  6. Pick a big model:          ./35-switch-model.sh deepseek-v4-flash     (or qwen35-397b)
  Fan / power-limit scripts touch the card's sysfs and belong on the HOST, not in the container.
EOF
((GPU)) && echo "  GPU check inside the container: vulkaninfo --summary   (should list a Vega 10 / RADV device)"
exit 0
