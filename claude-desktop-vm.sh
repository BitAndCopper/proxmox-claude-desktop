#!/usr/bin/env bash
# ==============================================================================
# Claude Desktop VM for Proxmox VE
#
# Creates a Debian 13 virtual machine that runs the official Claude Desktop
# app (Linux beta) on an always-on XFCE desktop, reachable from any browser
# over HTTPS (noVNC). Run on the Proxmox VE host as root:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main/claude-desktop-vm.sh)"
#
# Source: https://github.com/BitAndCopper/proxmox-claude-desktop
# License: MIT
# ==============================================================================
set -Eeuo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main}"
IMAGE_URL="${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-amd64.qcow2}"
CACHE_DIR="/var/lib/vz/template/cache"
APP="Claude Desktop VM"

# ---------------------------------------------------------------- look & feel
YW=$'\033[33m'; GN=$'\033[1;92m'; RD=$'\033[01;31m'; BL=$'\033[36m'; BOLD=$'\033[1m'; CL=$'\033[m'
CM="${GN}✓${CL}"; CROSS="${RD}✗${CL}"
msg_info()  { echo -e " ${YW}…${CL} $1"; }
msg_ok()    { echo -e " ${CM} ${GN}$1${CL}"; }
msg_warn()  { echo -e " ${YW}!${CL} ${YW}$1${CL}"; }
msg_error() { echo -e " ${CROSS} ${RD}$1${CL}"; }

header() {
  clear
  cat <<"EOF"
   _____ _                 _        _____            _    _
  / ____| |               | |      |  __ \          | |  | |
 | |    | | __ _ _   _  __| | ___  | |  | | ___  ___| | _| |_ ___  _ __
 | |    | |/ _` | | | |/ _` |/ _ \ | |  | |/ _ \/ __| |/ / __/ _ \| '_ \
 | |____| | (_| | |_| | (_| |  __/ | |__| |  __/\__ \   <| || (_) | |_) |
  \_____|_|\__,_|\__,_|\__,_|\___| |_____/ \___||___/_|\_\\__\___/| .__/
                                   Proxmox VM · browser access   | |
                                                                 |_|
EOF
}

WORK_DIR=""
VMID=""
VM_CREATED="no"
cleanup() {
  [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
}
on_error() {
  local code=$? line=$1 cmd=$2
  msg_error "Failed (exit ${code}) at line ${line}: ${cmd}"
  if [[ "$VM_CREATED" == "yes" && -n "$VMID" ]]; then
    msg_warn "Removing half-created VM ${VMID}"
    qm stop "$VMID" >/dev/null 2>&1 || true
    qm destroy "$VMID" --purge >/dev/null 2>&1 || true
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

# ---------------------------------------------------------------- pre-checks
header
[[ $EUID -eq 0 ]] || { msg_error "Run this script as root on the Proxmox VE host."; exit 1; }
command -v pveversion >/dev/null 2>&1 || { msg_error "This does not look like a Proxmox VE host (pveversion not found)."; exit 1; }
[[ "$(dpkg --print-architecture)" == "amd64" ]] || { msg_error "Only amd64 Proxmox hosts are supported."; exit 1; }
command -v whiptail >/dev/null 2>&1 || apt-get install -y whiptail >/dev/null

whiptail --backtitle "Proxmox VE Helper Scripts" --title "$APP" --yesno \
  "This creates a new Debian 13 VM running Claude Desktop (official Linux beta) on an always-on desktop you open in your browser.\n\nProceed?" 12 72 || exit 0

# ---------------------------------------------------------------- settings
NEXTID="$(pvesh get /cluster/nextid)"
VMID="$NEXTID"
HN="claude-desktop"
CORES="4"
RAM="8192"
DISK="40G"
BRIDGE="vmbr0"
VLAN=""
CPU_TYPE="host"
IPCONFIG="ip=dhcp"
START_VM="yes"
DESKTOP_USER="claude"
GEOMETRY="1920x1080"
TAGS="claude;ai"

pick_storage() {
  local -a menu=()
  local line name type free
  while read -r line; do
    name=$(awk '{print $1}' <<<"$line")
    type=$(awk '{print $2}' <<<"$line")
    free=$(awk '{printf "%.1fG", $6/1024/1024}' <<<"$line")
    menu+=("$name" "${type} · ${free} free" "OFF")
  done < <(pvesm status -content images | awk 'NR>1')
  if [[ ${#menu[@]} -eq 0 ]]; then
    msg_error "No storage that can hold VM disks was found."
    exit 1
  elif [[ ${#menu[@]} -eq 3 ]]; then
    STORAGE="${menu[0]}"
  else
    menu[2]="ON"
    STORAGE=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "Storage" --radiolist \
      "Where should the VM disk go?" 16 64 6 "${menu[@]}" 3>&1 1>&2 2>&3) || exit 0
  fi
}

ask() { # ask <title> <prompt> <default>
  whiptail --backtitle "Proxmox VE Helper Scripts" --title "$1" --inputbox "$2" 9 64 "$3" 3>&1 1>&2 2>&3
}

if whiptail --backtitle "Proxmox VE Helper Scripts" --title "Settings" --yesno \
  "Use default settings?\n\n  VM ID: ${VMID}\n  Hostname: ${HN}\n  CPU: ${CORES} cores (type host)\n  RAM: ${RAM} MiB\n  Disk: ${DISK}\n  Network: ${BRIDGE}, DHCP\n  Screen: ${GEOMETRY} (resizes to your browser)\n  Tags: ${TAGS}" \
  19 64 --yes-button "Default" --no-button "Advanced"; then
  :
else
  VMID=$(ask "VM ID" "Virtual machine ID" "$VMID") || exit 0
  HN=$(ask "Hostname" "VM hostname" "$HN") || exit 0
  CORES=$(ask "CPU" "CPU cores (4+ recommended)" "$CORES") || exit 0
  RAM=$(ask "Memory" "RAM in MiB (8192+ recommended, 16384 if you use Cowork)" "$RAM") || exit 0
  DISK=$(ask "Disk" "Disk size (e.g. 40G)" "$DISK") || exit 0
  BRIDGE=$(ask "Network" "Bridge" "$BRIDGE") || exit 0
  VLAN=$(ask "VLAN" "VLAN tag (leave empty for none)" "$VLAN") || exit 0
  IPCONFIG=$(ask "IP address" "ip=dhcp, or a static address like: ip=192.168.1.50/24,gw=192.168.1.1" "$IPCONFIG") || exit 0
  GEOMETRY=$(ask "Screen" "Starting desktop size (it follows your browser window)" "$GEOMETRY") || exit 0
  TAGS=$(ask "Tags" "Proxmox tags, separated by ; (letters, numbers, - and _)" "$TAGS") || exit 0
  if whiptail --backtitle "Proxmox VE Helper Scripts" --title "Start" --yesno "Start the VM when it's created?" 8 50; then
    START_VM="yes"
  else
    START_VM="no"
  fi
fi

[[ "$VMID" =~ ^[0-9]+$ ]] || { msg_error "VM ID must be a number."; exit 1; }
if qm status "$VMID" >/dev/null 2>&1 || pct status "$VMID" >/dev/null 2>&1; then
  msg_error "ID ${VMID} is already in use."
  exit 1
fi
[[ "$DISK" =~ ^[0-9]+G$ ]] || DISK="${DISK%G}G"
[[ "${DISK%G}" -ge 20 ]] || { msg_error "Disk must be at least 20G."; exit 1; }
[[ "$GEOMETRY" =~ ^[0-9]+x[0-9]+$ ]] || GEOMETRY="1920x1080"
# Proxmox tags: lowercase, split on ; , or spaces, keep only valid characters.
TAGS="$(tr 'A-Z,' 'a-z;' <<<"$TAGS" | tr ' ' ';' | tr -cd 'a-z0-9_;+.-' | sed 's/;;*/;/g; s/^;//; s/;$//')"
[[ -n "$TAGS" ]] || TAGS="claude"

pick_storage
msg_ok "Using storage ${BL}${STORAGE}${CL}"

if ! grep -qE 'vmx|svm' /proc/cpuinfo; then
  msg_warn "This CPU does not expose hardware virtualization. Claude works, but Cowork will not."
else
  NESTED="$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo "?")"
  if [[ "$NESTED" != "Y" && "$NESTED" != "1" ]]; then
    msg_warn "Nested virtualization looks off on this host. Claude works, but Cowork needs it (see README)."
  fi
fi

# ---------------------------------------------------------------- tools
if ! command -v virt-customize >/dev/null 2>&1; then
  msg_info "Installing libguestfs-tools (needed to prepare the image)"
  apt-get update -qq >/dev/null
  apt-get install -y -qq libguestfs-tools >/dev/null
  msg_ok "Installed libguestfs-tools"
fi

# ---------------------------------------------------------------- image
WORK_DIR="$(mktemp -d)"
mkdir -p "$CACHE_DIR"
CACHE_FILE="${CACHE_DIR}/$(basename "$IMAGE_URL")"
if [[ -s "$CACHE_FILE" && -z "$(find "$CACHE_FILE" -mtime +7 2>/dev/null)" ]]; then
  msg_ok "Using cached Debian 13 image"
else
  msg_info "Downloading the Debian 13 cloud image"
  curl -fL --progress-bar -o "${CACHE_FILE}.part" "$IMAGE_URL"
  mv "${CACHE_FILE}.part" "$CACHE_FILE"
  msg_ok "Downloaded Debian 13 image"
fi
WORK_FILE="${WORK_DIR}/claude-desktop.qcow2"
cp "$CACHE_FILE" "$WORK_FILE"

# Guest setup script: use the copy next to this script, else fetch from GitHub.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")"
GUEST_SETUP="${WORK_DIR}/claude-vm-setup"
if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/guest/claude-vm-setup.sh" ]]; then
  cp "${SCRIPT_DIR}/guest/claude-vm-setup.sh" "$GUEST_SETUP"
else
  curl -fsSL -o "$GUEST_SETUP" "${REPO_RAW}/guest/claude-vm-setup.sh"
fi
bash -n "$GUEST_SETUP"

PASSWORD="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16)"
printf '%s' "$PASSWORD" > "${WORK_DIR}/password"
chmod 600 "${WORK_DIR}/password"

cat > "${WORK_DIR}/claude-vm-setup.service" <<EOF
[Unit]
Description=Claude Desktop VM first-boot setup
Wants=network-online.target
After=network-online.target
ConditionPathExists=!/var/lib/claude-vm-setup.done

[Service]
Type=simple
Environment=DESKTOP_USER=${DESKTOP_USER}
Environment=GEOMETRY=${GEOMETRY}
ExecStart=/usr/local/sbin/claude-vm-setup
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF

msg_info "Preparing the image (this takes a minute)"
export LIBGUESTFS_BACKEND=direct
virt-customize -q -a "$WORK_FILE" \
  --upload "${GUEST_SETUP}:/usr/local/sbin/claude-vm-setup" \
  --chmod "0755:/usr/local/sbin/claude-vm-setup" \
  --upload "${WORK_DIR}/claude-vm-setup.service:/etc/systemd/system/claude-vm-setup.service" \
  --upload "${WORK_DIR}/password:/root/.claude-vm-password" \
  --chmod "0600:/root/.claude-vm-password" \
  --run-command "systemctl enable claude-vm-setup.service" \
  --run-command "echo INSTALLING > /etc/claude-vm-status" \
  >/dev/null
rm -f "${WORK_DIR}/password"
msg_ok "Prepared the image"

# ---------------------------------------------------------------- VM
msg_info "Creating VM ${VMID} (${HN})"
NET="virtio,bridge=${BRIDGE}"
[[ -n "$VLAN" ]] && NET+=",tag=${VLAN}"
qm create "$VMID" \
  --name "$HN" \
  --description "Claude Desktop (official Linux beta) with browser access. Open https://<vm-ip>/ · https://github.com/BitAndCopper/proxmox-claude-desktop" \
  --tags "$TAGS" \
  --machine q35 --bios ovmf --ostype l26 \
  --cpu "$CPU_TYPE" --cores "$CORES" --memory "$RAM" \
  --scsihw virtio-scsi-single \
  --net0 "$NET" \
  --agent enabled=1 \
  --vga std \
  --serial0 socket \
  --onboot 1 >/dev/null
VM_CREATED="yes"

qm set "$VMID" --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=0" >/dev/null
qm set "$VMID" --scsi0 "${STORAGE}:0,import-from=${WORK_FILE},discard=on,ssd=1,iothread=1" >/dev/null
qm resize "$VMID" scsi0 "$DISK" >/dev/null
qm set "$VMID" --ide2 "${STORAGE}:cloudinit" --boot order=scsi0 --ipconfig0 "$IPCONFIG" >/dev/null
qm set "$VMID" --ciupgrade 0 >/dev/null 2>&1 || true
msg_ok "Created VM ${VMID}"

if [[ "$START_VM" == "yes" ]]; then
  msg_info "Starting VM"
  qm start "$VMID"
  msg_ok "Started VM"
fi
VM_CREATED="no"  # from here on, never auto-delete the VM (e.g. on Ctrl-C)

# ---------------------------------------------------------------- wait for IP
VM_IP=""
if [[ "$START_VM" == "yes" ]]; then
  msg_info "Waiting for the VM to report its IP (the guest agent installs on first boot)"
  for _ in $(seq 1 60); do
    VM_IP=$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null |
      grep -oE '"ip-address" *: *"([0-9]{1,3}\.){3}[0-9]{1,3}"' |
      grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | grep -v '^127\.' | head -1 || true)
    [[ -n "$VM_IP" ]] && break
    sleep 5
  done
  if [[ -n "$VM_IP" ]]; then msg_ok "VM IP is ${VM_IP}"; else msg_warn "No IP reported yet. Check your router or the VM's Summary page."; fi
fi

# ---------------------------------------------------------------- wait for setup
SETUP_STATE="unknown"
if [[ -n "$VM_IP" ]]; then
  msg_info "Installing the desktop and Claude inside the VM (about 5-15 minutes, Ctrl-C is safe)"
  for _ in $(seq 1 120); do
    OUT=$(qm guest exec "$VMID" -- cat /etc/claude-vm-status 2>/dev/null || true)
    if grep -q READY <<<"$OUT"; then SETUP_STATE="ready"; break; fi
    if grep -q FAILED <<<"$OUT"; then SETUP_STATE="failed"; break; fi
    sleep 10
  done
  case "$SETUP_STATE" in
  ready) msg_ok "Claude Desktop is installed and the web desktop is running" ;;
  failed) msg_error "Setup inside the VM failed. See the log with: qm guest exec ${VMID} -- tail -n 40 /var/log/claude-vm-setup.log" ;;
  *) msg_warn "Setup is still running. Check it with: qm guest exec ${VMID} -- tail -n 20 /var/log/claude-vm-setup.log" ;;
  esac
fi

# ---------------------------------------------------------------- summary
URL="https://${VM_IP:-<vm-ip>}/"
echo
echo -e "${BOLD}${GN}${APP} created${CL}"
echo -e "  VM ID     : ${BL}${VMID}${CL}  (${HN})"
echo -e "  Web       : ${BL}${URL}${CL}"
echo -e "  User      : ${BL}${DESKTOP_USER}${CL}"
echo -e "  Password  : ${BL}${PASSWORD}${CL}"
echo
if [[ "$SETUP_STATE" != "ready" ]]; then
  echo -e "  ${YW}The first boot installs the desktop and Claude (about 10 minutes)."
  echo -e "  Progress: ${BL}qm guest exec ${VMID} -- tail -n 20 /var/log/claude-vm-setup.log${CL}"
fi
echo -e "  ${YW}Your browser will warn about the self-signed certificate; accept it once.${CL}"
echo
echo -e "  ${BOLD}Save the password now, it is not stored on the host.${CL}"
echo -e "  Change it later inside the VM with: ${BL}sudo claude-vm-passwd${CL}"
echo
