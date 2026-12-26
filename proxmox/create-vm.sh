#!/usr/bin/env bash
# Run on the PROXMOX HOST as root. Creates an Arch Linux VM (cloud image + cloud-init) for the assistant stack.
# The LXC script (create-lxc.sh) is lighter and shares the GPU more easily; use a VM when you want a full,
# separate kernel (e.g. snapshots/migration, or stronger isolation for the agent).
#
#   ./create-vm.sh --user NAME [--ssh-key ~/.ssh/id_ed25519.pub] [--password] [--id 220] [--mem-gb 256] [--node auto|0|1]
#                  [--storage local-lvm] [--disk-gb 64] [--models-gb 500] [--bridge vmbr0]
#                  [--gpu] [--bind-vfio] [--dry-run]
#
# What it sets up:
#   - q35 VM, CPU type "host" (keeps AVX-512 for llama.cpp), one virtual socket with the cores of ONE host NUMA node,
#     vCPUs pinned to that node (--affinity) and memory preferred on it, ballooning off, starts on boot
#   - Arch cloud image as the system disk (--disk-gb), plus a second disk (--models-gb) formatted and mounted at /srv/models
#   - --password asks for a password (typed twice, not echoed); --password-file FILE reads it from the first line
#     of a file instead. Needed for the console and sudo. Give --ssh-key, a password, or both.
#   - cloud-init: your user with your SSH key and/or password, DHCP, qemu-guest-agent and base tools installed on first boot
#   - --gpu: PCI passthrough of the MI25 (needs IOMMU on and the card bound to vfio-pci; see --bind-vfio)
#   - --bind-vfio: writes the host config that reserves the MI25 for VMs (vfio-pci) and asks you to reboot.
#     After that the card is no longer usable by containers on this host.
#
# GPU passthrough caveat: Vega cards (MI25 included) have the AMD "reset bug". The card often works only for the
# first VM start after a host boot; restarting the VM can need a host reboot. The vendor-reset module that worked
# around this does not build on recent Proxmox kernels. If that bites, use create-lxc.sh --gpu instead.
set -euo pipefail

ID=220 MEM_GB=256 NODE=auto STORAGE=local-lvm DISK_GB=64 MODELS_GB=500 BRIDGE=vmbr0 USERNAME="" SSHKEY="" PASSWORD="" ASKPW=0 GPU=0 VFIO=0 DRY=0
IMG_URL="https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2"
while (($#)); do
  case "$1" in
    --id) ID="$2"; shift 2 ;;
    --mem-gb) MEM_GB="$2"; shift 2 ;;
    --node) NODE="$2"; shift 2 ;;
    --storage) STORAGE="$2"; shift 2 ;;
    --disk-gb) DISK_GB="$2"; shift 2 ;;
    --models-gb) MODELS_GB="$2"; shift 2 ;;
    --bridge) BRIDGE="$2"; shift 2 ;;
    --user) USERNAME="$2"; shift 2 ;;
    --ssh-key) SSHKEY="$2"; shift 2 ;;
    --password) ASKPW=1; shift ;;
    --password-file) [[ -r "$2" ]] || { echo "cannot read $2" >&2; exit 1; }; PASSWORD="$(head -n1 "$2")"; shift 2 ;;
    --gpu) GPU=1; shift ;;
    --bind-vfio) VFIO=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 1 ;;
  esac
done

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ok\033[0m  %s\n' "$*"; }
warn() { printf '\033[1;33mwarn\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31mfail\033[0m  %s\n' "$*" >&2; exit 1; }
run()  { if ((DRY)); then echo "     [dry-run] $*"; else "$@"; fi; }

((EUID == 0)) || die "Run as root on the Proxmox host."
command -v qm >/dev/null || die "qm not found: this must run on the Proxmox host, not inside a guest."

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

# --- find the MI25 (Vega 10: 1002:686x / 687x) ------------------------------------------------------------
find_gpu() {
  local d
  for d in /sys/bus/pci/devices/*; do
    [[ "$(cat "$d/vendor" 2>/dev/null)" == 0x1002 && "$(cat "$d/device" 2>/dev/null)" =~ ^0x68[67][0-9a-f]$ ]] || continue
    [[ "$(cat "$d/class" 2>/dev/null)" =~ ^0x03 ]] || continue   # display/3D controller, not its audio/bridge functions
    basename "$d"; return 0
  done
  return 1
}

# --- --bind-vfio: host config only, then stop ---------------------------------------------------------------
if ((VFIO)); then
  addr="$(find_gpu)" || die "No Vega 10 card found on the host."
  ids="$(printf '%s:%s' "$(sed 's/0x//' "/sys/bus/pci/devices/$addr/vendor")" "$(sed 's/0x//' "/sys/bus/pci/devices/$addr/device")")"
  grep -qE 'intel_iommu=on|amd_iommu=on' /proc/cmdline || warn "IOMMU not on the kernel command line. Add intel_iommu=on iommu=pt (GRUB: /etc/default/grub, then update-grub; systemd-boot: /etc/kernel/cmdline, then proxmox-boot-tool refresh)."
  log "Reserving $addr ($ids) for vfio-pci"
  if ((DRY)); then echo "     [dry-run] write /etc/modprobe.d/vfio-mi25.conf, add vfio modules, update-initramfs -u -k all"
  else
    printf 'options vfio-pci ids=%s\nsoftdep amdgpu pre: vfio-pci\n' "$ids" >/etc/modprobe.d/vfio-mi25.conf
    for m in vfio vfio_iommu_type1 vfio_pci; do grep -qx "$m" /etc/modules 2>/dev/null || echo "$m" >>/etc/modules; done
    update-initramfs -u -k all >/dev/null
  fi
  ok "Done. Reboot the host, check with:  lspci -nnk -s $addr   (Kernel driver in use: vfio-pci), then run this script with --gpu."
  echo "     Undo: rm /etc/modprobe.d/vfio-mi25.conf && update-initramfs -u -k all && reboot"
  exit 0
fi

[[ "$ID" =~ ^[0-9]+$ ]] || die "--id must be a number"
qm status "$ID" >/dev/null 2>&1 && die "VM $ID already exists. Pick another --id."
[[ -n "$USERNAME" ]] || die "--user is required: the Linux user to create in the VM (e.g. --user youruser)."
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "--user must be a plain Linux user name"
if ((ASKPW)) && [[ -z "$PASSWORD" ]]; then
  [[ -t 0 ]] || die "--password needs a terminal to ask on; use --password-file FILE instead."
  read -r -s -p "Password for $USERNAME in the VM: " PASSWORD; echo
  read -r -s -p "Again: " pw2; echo
  [[ "$PASSWORD" == "$pw2" ]] || die "Passwords did not match."
  unset pw2
fi
if [[ -n "$PASSWORD" ]]; then
  ((${#PASSWORD} >= 8)) || die "Use a password of at least 8 characters."
  [[ "$PASSWORD" != *$'\n'* ]] || die "The password cannot contain a newline."
fi
[[ -n "$SSHKEY" || -n "$PASSWORD" ]] || die "Give --ssh-key FILE.pub, --password, or both: cloud images have no default password."
if [[ -n "$SSHKEY" ]]; then
  [[ -s "$SSHKEY" ]] || die "--ssh-key $SSHKEY: file not found or empty."
  grep -q '^ssh-' "$SSHKEY" || grep -q '^ecdsa-' "$SSHKEY" || die "$SSHKEY does not look like a public key (use the .pub file)."
fi

# --- memory -------------------------------------------------------------------------------------------------
host_gb=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo)
((MEM_GB <= host_gb - 16)) || die "--mem-gb ${MEM_GB} leaves under 16 GB for the host (it has ${host_gb} GB)."
ok "Host RAM ${host_gb} GB; VM gets ${MEM_GB} GB (ballooning off, so it is reserved)"

# --- GPU checks -------------------------------------------------------------------------------------------------
gpu_addr="" gpu_node=-1
if ((GPU)); then
  gpu_addr="$(find_gpu)" || die "No Vega 10 card found on the host."
  [[ -n "$(ls /sys/kernel/iommu_groups 2>/dev/null)" ]] || die "IOMMU is off. Enable VT-d in the BIOS and run: $0 --bind-vfio"
  drv="$(basename "$(readlink -f "/sys/bus/pci/devices/$gpu_addr/driver" 2>/dev/null)" 2>/dev/null || true)"
  [[ "$drv" == vfio-pci ]] || die "The MI25 ($gpu_addr) uses driver '${drv:-none}', not vfio-pci. Run: $0 --bind-vfio  then reboot."
  grp="$(basename "$(readlink -f "/sys/bus/pci/devices/$gpu_addr/iommu_group")")"
  others="$(ls "/sys/kernel/iommu_groups/$grp/devices" | grep -v "^${gpu_addr%.*}" || true)"
  [[ -z "$others" ]] || warn "IOMMU group $grp also holds: $others. They go to the VM with the card or block passthrough; try another PCIe slot."
  gpu_node="$(cat "/sys/bus/pci/devices/$gpu_addr/numa_node" 2>/dev/null || echo -1)"
  ok "GPU $gpu_addr on vfio-pci, IOMMU group $grp, NUMA node $gpu_node"
  warn "Vega reset bug: if the VM cannot start a second time without a host reboot, use create-lxc.sh --gpu instead."
fi

# --- NUMA ---------------------------------------------------------------------------------------------------------
if [[ "$NODE" == auto ]]; then NODE=0; ((gpu_node >= 0)) && NODE=$gpu_node; fi
cpus="$(cat /sys/devices/system/node/node"$NODE"/cpulist 2>/dev/null)" || die "NUMA node $NODE does not exist."
ncpu=$(( $(sed 's/,/\n/g' <<<"$cpus" | awk -F- '{n += (NF==2 ? $2-$1+1 : 1)} END{print n}') ))
node_gb=$(awk '/MemTotal/{print int($4/1048576)}' /sys/devices/system/node/node"$NODE"/meminfo)
ok "NUMA node $NODE: CPUs $cpus ($ncpu threads), ${node_gb} GB local RAM"
((MEM_GB <= node_gb)) || warn "${MEM_GB} GB is more than node $NODE's ${node_gb} GB: the rest comes from the other socket (memory policy is 'preferred', not 'bind', so it still starts)."

# --- storage --------------------------------------------------------------------------------------------------------
check_storage images
snip_store="$(pvesm status --content snippets 2>/dev/null | awk 'NR>1{print $1; exit}')"
[[ -n "$snip_store" ]] || die "No storage allows 'snippets' (needed for the first-boot setup). Enable it once: pvesm set local --content iso,vztmpl,backup,snippets"
snip_dir="$(pvesm path "$snip_store:snippets/x" 2>/dev/null | sed 's#/x$##')"
[[ -n "$snip_dir" ]] || snip_dir=/var/lib/vz/snippets

# --- image ---------------------------------------------------------------------------------------------------------
img_dir=/var/lib/vz/template/cache; img="$img_dir/arch-cloudimg.qcow2"
log "Downloading the Arch cloud image (checksum verified)"
run mkdir -p "$img_dir"
if ((DRY)); then echo "     [dry-run] curl $IMG_URL"
else
  curl -fL --retry 3 -o "$img.new" "$IMG_URL" || die "Download failed: $IMG_URL"
  want="$(curl -fsSL "$IMG_URL.SHA256" | awk '{print $1}')"
  [[ -n "$want" && "$(sha256sum "$img.new" | awk '{print $1}')" == "$want" ]] || { rm -f "$img.new"; die "Checksum mismatch for the cloud image."; }
  mv "$img.new" "$img"
fi
ok "Image ready"

# --- first-boot setup (cloud-init vendor data) -------------------------------------------------------------------------
vendor="$snip_dir/ai-vm-$ID.yaml"
read -r -d '' VENDOR <<EOF || true
#cloud-config
package_update: true
ssh_pwauth: $([[ -z "$SSHKEY" ]] && echo true || echo false)
packages: [base-devel, git, sudo, curl, python, numactl, vulkan-tools, qemu-guest-agent, pciutils]
disk_setup:
  /dev/sdb: {table_type: gpt, layout: true, overwrite: false}
fs_setup:
  - {label: models, filesystem: ext4, device: /dev/sdb, partition: auto, overwrite: false}
mounts:
  - [LABEL=models, /srv/models, ext4, "defaults,nofail", "0", "2"]
runcmd:
  - [systemctl, enable, --now, qemu-guest-agent]
  - [bash, -c, "for g in render video; do getent group \$g || groupadd -r \$g; done; usermod -aG wheel,render,video $USERNAME"]
  - [loginctl, enable-linger, $USERNAME]
  - [bash, -c, "mkdir -p /srv/models && chown $USERNAME: /srv/models"]
EOF
if ((DRY)); then echo "     [dry-run] write $vendor"; else mkdir -p "$snip_dir"; printf '%s\n' "$VENDOR" >"$vendor"; fi

# --- create --------------------------------------------------------------------------------------------------------------
log "Creating VM $ID"
run qm create "$ID" --name ai-assistant --ostype l26 --machine q35 --cpu host \
  --sockets 1 --cores "$ncpu" --numa 1 --affinity "$cpus" \
  --numa0 "cpus=0-$((ncpu - 1)),hostnodes=$NODE,memory=$((MEM_GB * 1024)),policy=preferred" \
  --memory $((MEM_GB * 1024)) --balloon 0 \
  --scsihw virtio-scsi-single --net0 "virtio,bridge=${BRIDGE}" \
  --serial0 socket --vga serial0 --agent enabled=1 --onboot 1
run qm set "$ID" --scsi0 "${STORAGE}:0,import-from=${img},discard=on,iothread=1"
run qm resize "$ID" scsi0 "${DISK_GB}G"
run qm set "$ID" --scsi1 "${STORAGE}:${MODELS_GB},discard=on,iothread=1"
run qm set "$ID" --ide2 "${STORAGE}:cloudinit" --boot order=scsi0
run qm set "$ID" --ciuser "$USERNAME" --ipconfig0 ip=dhcp --cicustom "vendor=${snip_store}:snippets/ai-vm-$ID.yaml"
if [[ -n "$SSHKEY" ]]; then run qm set "$ID" --sshkeys "$SSHKEY"; fi
if [[ -n "$PASSWORD" ]]; then  # Proxmox stores only a hash of it in the VM config
  if ((DRY)); then echo "     [dry-run] qm set $ID --cipassword '********'"; else qm set "$ID" --cipassword "$PASSWORD" >/dev/null; fi
  ok "Password set for $USERNAME (console, sudo$([[ -z "$SSHKEY" ]] && echo ', and SSH'))"
fi
PW_SET=""; [[ -z "$PASSWORD" ]] || PW_SET=1; unset PASSWORD
if ((GPU)); then run qm set "$ID" --hostpci0 "${gpu_addr},pcie=1"; fi
ok "VM $ID configured"

log "Starting"
run qm start "$ID"

cat <<EOF

Next steps
  1. Wait 2-3 minutes for first boot, then find its address:   qm guest cmd $ID network-get-interfaces
  2. Copy the bundle in:   scp mi25-assistant.tar.gz $USERNAME@<vm-ip>:
  3. In the VM (ssh $USERNAME@<vm-ip>):
EOF
[[ -n "${PW_SET:-}" ]] || echo "       sudo passwd $USERNAME                      # no --password given: set one, the scripts call sudo"
cat <<EOF
       tar xzf mi25-assistant.tar.gz && cd mi25-assistant
       echo 'MODEL_DIR="/srv/models"' >> config.local.env
EOF
if ((GPU)); then
  echo "       ./install-all.sh --power            # the card belongs to the VM, so power and fan scripts run here"
  echo "     Check the card first: lspci -nnk | grep -A3 Vega ; vulkaninfo --summary"
else
  echo "       ./install-all.sh --container         # no GPU: skips the GPU preflight; llama.cpp runs on the CPU"
fi
echo "  4. Pick a big model:  ./35-switch-model.sh deepseek-v4-flash   (or qwen35-397b)"
exit 0
