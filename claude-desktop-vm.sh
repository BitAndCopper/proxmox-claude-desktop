#!/usr/bin/env bash
# shellcheck disable=SC2034  # settings reach the VM by name via write_env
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
   ________                __        ____            __   __
  / ____/ /___ ___  ______/ /__     / __ \___  _____/ /__/ /_____  ____
 / /   / / __ `/ / / / __  / _ \   / / / / _ \/ ___/ //_/ __/ __ \/ __ \
/ /___/ / /_/ / /_/ / /_/ /  __/  / /_/ /  __(__  ) ,< / /_/ /_/ / /_/ /
\____/_/\__,_/\__,_/\__,_/\___/  /_____/\___/____/_/|_|\__/\____/ .___/
                                                               /_/
      Claude Desktop in your browser · Proxmox VM (with Cowork)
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

# ---------------------------------------------------------------- shared helpers
# Puts the guest setup script at $1: the copy next to this script, else GitHub.
get_guest_setup() {
  local dest=$1 script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "")"
  if [[ -n "$script_dir" && -f "${script_dir}/guest/claude-vm-setup.sh" ]]; then
    cp "${script_dir}/guest/claude-vm-setup.sh" "$dest"
  else
    curl -fsSL -o "$dest" "${REPO_RAW}/guest/claude-vm-setup.sh"
  fi
  bash -n "$dest"
}

# Polls /etc/claude-vm-status inside the VM. Sets SETUP_STATE.
wait_for_setup() {
  local vmid=$1 out
  SETUP_STATE="unknown"
  for _ in $(seq 1 120); do
    out=$(qm guest exec "$vmid" -- cat /etc/claude-vm-status 2>/dev/null || true)
    if grep -q READY <<<"$out"; then SETUP_STATE="ready"; return 0; fi
    if grep -q FAILED <<<"$out"; then SETUP_STATE="failed"; return 0; fi
    sleep 10
  done
}

report_setup() {
  local vmid=$1
  case "$SETUP_STATE" in
  ready) msg_ok "Claude Desktop is installed and running" ;;
  failed) msg_error "Setup inside the VM failed. See the log with: qm guest exec ${vmid} -- tail -n 40 /var/log/claude-vm-setup.log" ;;
  *) msg_warn "Setup is still running. Check it with: qm guest exec ${vmid} -- tail -n 20 /var/log/claude-vm-setup.log" ;;
  esac
}

# Writes shell-quoted KEY=value lines (safe to `source` inside the VM).
write_env() { # write_env <file> KEY...
  local file=$1 key
  shift
  : > "$file"
  for key in "$@"; do printf '%s=%q\n' "$key" "${!key}" >> "$file"; done
}

# ---------------------------------------------------------------- update mode
update_existing() {
  local -a menu=()
  local id name
  while read -r id name _; do
    if qm config "$id" 2>/dev/null | grep -q 'proxmox-claude-desktop'; then
      menu+=("$id" "$name")
    fi
  done < <(qm list | awk 'NR>1 {print $1, $2}')
  if [[ ${#menu[@]} -eq 0 ]]; then
    msg_error "No Claude Desktop VMs were found on this node."
    exit 1
  fi
  UPDATE_ID=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "Update" --menu \
    "Which VM should be updated?" 16 64 6 "${menu[@]}" 3>&1 1>&2 2>&3) || exit 0

  if ! qm guest cmd "$UPDATE_ID" ping >/dev/null 2>&1; then
    msg_error "VM ${UPDATE_ID} is not running or its guest agent isn't answering. Start it and try again."
    exit 1
  fi

  TS_AUTHKEY=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "Tailscale (optional)" --passwordbox \
    "To join your tailnet now, paste a Tailscale auth key. Leave empty to skip." 10 70 3>&1 1>&2 2>&3) || exit 0

  WORK_DIR="$(mktemp -d)"
  msg_info "Fetching the latest setup script"
  get_guest_setup "${WORK_DIR}/claude-vm-setup"
  qm guest exec "$UPDATE_ID" --pass-stdin 1 -- tee /usr/local/sbin/claude-vm-setup.new \
    < "${WORK_DIR}/claude-vm-setup" >/dev/null
  if [[ -n "$TS_AUTHKEY" ]]; then
    write_env "${WORK_DIR}/secrets" TS_AUTHKEY
    qm guest exec "$UPDATE_ID" --pass-stdin 1 -- bash -c 'umask 077; cat > /root/.claude-vm-secrets' \
      < "${WORK_DIR}/secrets" >/dev/null
  fi
  # shellcheck disable=SC2016  # expands inside the VM
  qm guest exec "$UPDATE_ID" -- bash -c \
    'install -m 0755 /usr/local/sbin/claude-vm-setup.new /usr/local/sbin/claude-vm-setup && rm -f /usr/local/sbin/claude-vm-setup.new && echo INSTALLING > /etc/claude-vm-status && systemd-run --collect --unit="claude-vm-update-run-$(date +%s)" /usr/local/sbin/claude-vm-setup --update' >/dev/null
  msg_ok "Started the update inside VM ${UPDATE_ID}"

  msg_info "Updating Debian, Claude Desktop and the VM setup (a few minutes, Ctrl-C is safe)"
  wait_for_setup "$UPDATE_ID"
  report_setup "$UPDATE_ID"
  [[ "$SETUP_STATE" == "ready" ]] && echo -e "\n  Claude was left running. Quit and reopen Claude to load a new version.\n"
  exit 0
}

ACTION=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "$APP" --menu \
  "Claude Desktop (official Linux beta) in a VM, so Cowork works. Open its address and the browser tab is just Claude.\n\nFor a lighter setup without Cowork, use claude-desktop.sh (container) instead.\n\nWhat would you like to do?" 17 76 2 \
  "new" "Create a new Claude Desktop VM" \
  "update" "Update or repair an existing one" 3>&1 1>&2 2>&3) || exit 0
[[ "$ACTION" == "update" ]] && update_existing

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
AUTO_UPDATE="yes"
DEV_TOOLS="yes"
TS_AUTHKEY=""
WEB_PORT="8484"
MOUNT_TYPE="none"
MOUNT_SOURCE=""
SMB_USER=""
SMB_PASSWORD=""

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
  "Use default settings?\n\n  VM ID: ${VMID}\n  Hostname: ${HN}\n  CPU: ${CORES} cores (type host)\n  RAM: ${RAM} MiB\n  Disk: ${DISK}\n  Network: ${BRIDGE}, DHCP\n  Screen: ${GEOMETRY} (resizes to your browser)\n  Tags: ${TAGS}\n  Web page: https://<ip>:${WEB_PORT}/\n  Nightly updates: on\n  Claude Code CLI + dev tools: on\n  Tailscale / NAS folder: off (set in Advanced)" \
  23 70 --yes-button "Default" --no-button "Advanced"; then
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
  WEB_PORT=$(ask "Web port" "Port for the web page (https://<ip>:PORT/)" "$WEB_PORT") || exit 0
  if whiptail --backtitle "Proxmox VE Helper Scripts" --title "Updates" --yesno \
    "Install Debian, Claude Desktop and Claude Code updates automatically every night (around 4 AM VM time)?" 9 70; then
    AUTO_UPDATE="yes"
  else
    AUTO_UPDATE="no"
  fi
  if whiptail --backtitle "Proxmox VE Helper Scripts" --title "Dev tools" --yesno \
    "Install the Claude Code CLI plus git, Node.js, Python and build tools so Claude Code can build things in the VM?" 9 70; then
    DEV_TOOLS="yes"
  else
    DEV_TOOLS="no"
  fi
  TS_AUTHKEY=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "Tailscale (optional)" --passwordbox \
    "Paste a Tailscale auth key to reach the VM from anywhere without opening ports.\nCreate one at login.tailscale.com > Settings > Keys. Leave empty to skip." 11 74 3>&1 1>&2 2>&3) || exit 0
  MOUNT_TYPE=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "Projects folder" --menu \
    "Mount a folder from your NAS as ~/Projects in the VM?" 13 70 3 \
    "none" "No, keep projects on the VM disk" \
    "smb" "SMB / Windows share (//nas/share)" \
    "nfs" "NFS export (nas:/export/path)" 3>&1 1>&2 2>&3) || exit 0
  if [[ "$MOUNT_TYPE" == "smb" ]]; then
    MOUNT_SOURCE=$(ask "SMB share" "Share address, e.g. //192.168.1.10/projects" "//") || exit 0
    SMB_USER=$(ask "SMB user" "Username for the share" "") || exit 0
    SMB_PASSWORD=$(whiptail --backtitle "Proxmox VE Helper Scripts" --title "SMB password" --passwordbox \
      "Password for ${SMB_USER}" 9 64 3>&1 1>&2 2>&3) || exit 0
  elif [[ "$MOUNT_TYPE" == "nfs" ]]; then
    MOUNT_SOURCE=$(ask "NFS export" "Export, e.g. 192.168.1.10:/mnt/tank/projects" "") || exit 0
  fi
  [[ -n "$MOUNT_SOURCE" && "$MOUNT_SOURCE" != "//" ]] || MOUNT_TYPE="none"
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
[[ "$WEB_PORT" =~ ^[0-9]+$ && "$WEB_PORT" -ge 1 && "$WEB_PORT" -le 65535 && "$WEB_PORT" != "8443" ]] ||
  { msg_error "Web port must be 1-65535 (8443 is used by the Tailscale address)."; exit 1; }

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

GUEST_SETUP="${WORK_DIR}/claude-vm-setup"
get_guest_setup "$GUEST_SETUP"

TAILSCALE="no"
[[ -n "$TS_AUTHKEY" ]] && TAILSCALE="yes"
umask 077
write_env "${WORK_DIR}/secrets" TS_AUTHKEY SMB_PASSWORD
umask 022
write_env "${WORK_DIR}/settings.env" DESKTOP_USER GEOMETRY AUTO_UPDATE DEV_TOOLS TAILSCALE MOUNT_TYPE MOUNT_SOURCE SMB_USER WEB_PORT

cat > "${WORK_DIR}/claude-vm-setup.service" <<EOF
[Unit]
Description=Claude Desktop VM first-boot setup
Wants=network-online.target
After=network-online.target
ConditionPathExists=!/var/lib/claude-vm-setup.done

[Service]
Type=simple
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
  --mkdir /etc/claude-vm \
  --upload "${WORK_DIR}/settings.env:/etc/claude-vm/settings.env" \
  --upload "${WORK_DIR}/secrets:/root/.claude-vm-secrets" \
  --chmod "0600:/root/.claude-vm-secrets" \
  --run-command "systemctl enable claude-vm-setup.service" \
  --run-command "echo INSTALLING > /etc/claude-vm-status" \
  >/dev/null
rm -f "${WORK_DIR}/secrets"
msg_ok "Prepared the image"

# ---------------------------------------------------------------- VM
msg_info "Creating VM ${VMID} (${HN})"
NET="virtio,bridge=${BRIDGE}"
[[ -n "$VLAN" ]] && NET+=",tag=${VLAN}"
qm create "$VMID" \
  --name "$HN" \
  --description "Claude Desktop (official Linux beta) with browser access. Open https://<vm-ip>:${WEB_PORT}/ · https://github.com/BitAndCopper/proxmox-claude-desktop" \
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
  wait_for_setup "$VMID"
  report_setup "$VMID"
fi

# ---------------------------------------------------------------- summary
URL="https://${VM_IP:-<vm-ip>}:${WEB_PORT}/"
echo
echo -e "${BOLD}${GN}${APP} created${CL}"
echo -e "  VM ID     : ${BL}${VMID}${CL}  (${HN})"
echo -e "  Open      : ${BL}${URL}${CL}"
echo
if [[ "$SETUP_STATE" != "ready" ]]; then
  echo -e "  ${YW}The first boot installs the desktop and Claude (about 10 minutes)."
  echo -e "  Progress: ${BL}qm guest exec ${VMID} -- tail -n 20 /var/log/claude-vm-setup.log${CL}"
fi
echo -e "  ${YW}Your browser will warn about the self-signed certificate; accept it once."
echo -e "  The first visit asks you to create your password.${CL}"
if [[ -n "$TS_AUTHKEY" ]]; then
  echo -e "  Tailscale : ${BL}https://${HN}.<your-tailnet>.ts.net:8443/${CL} (needs MagicDNS + HTTPS on in Tailscale)"
fi
[[ "$MOUNT_TYPE" != "none" ]] && echo -e "  Projects  : ${BL}${MOUNT_SOURCE}${CL} mounted at ~/Projects"
echo -e "  Update    : re-run this script and pick ${BL}Update${CL}, or ${BL}claude-vm-update${CL} in the VM"
echo
