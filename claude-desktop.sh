#!/usr/bin/env bash
# shellcheck disable=SC2034  # settings reach the container by name via write_env
# ==============================================================================
# Claude Desktop (LXC) for Proxmox VE
#
# Creates a small Debian 13 container that runs the official Claude Desktop app
# (Linux beta) as a service. Open https://<ip>/ and the whole browser tab is
# Claude: no desktop, no taskbar. Run on the Proxmox VE host as root:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main/claude-desktop.sh)"
#
# Need Cowork? Use claude-desktop-vm.sh instead (Cowork needs a VM).
#
# Source: https://github.com/BitAndCopper/proxmox-claude-desktop
# License: MIT
# ==============================================================================
set -Eeuo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main}"
APP="Claude Desktop"
MARKER="proxmox-claude-desktop"
TPM_DEV="/dev/tpmrm0"

# ---------------------------------------------------------------- look & feel
YW=$'\033[33m'; GN=$'\033[1;92m'; RD=$'\033[01;31m'; BL=$'\033[36m'; BOLD=$'\033[1m'; CL=$'\033[m'
CM="${GN}✓${CL}"; CROSS="${RD}✗${CL}"
BT="Proxmox VE Helper Scripts"
msg_info()  { echo -e " ${YW}…${CL} $1"; }
msg_ok()    { echo -e " ${CM} ${GN}$1${CL}"; }
msg_warn()  { echo -e " ${YW}!${CL} ${YW}$1${CL}"; }
msg_error() { echo -e " ${CROSS} ${RD}$1${CL}"; }

header() {
  clear
  cat <<"EOF"
   ________                __
  / ____/ /___ ___  ______/ /__
 / /   / / __ `/ / / / __  / _ \
/ /___/ / /_/ / /_/ / /_/ /  __/
\____/_/\__,_/\__,_/\__,_/\___/
      Claude Desktop in your browser · Proxmox LXC
EOF
}

WORK_DIR=""
CTID=""
CT_CREATED="no"
cleanup() { [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf "$WORK_DIR"; return 0; }
on_error() {
  local code=$? line=$1 cmd=$2
  msg_error "Failed (exit ${code}) at line ${line}: ${cmd}"
  if [[ "$CT_CREATED" == "yes" && -n "$CTID" ]]; then
    msg_warn "Removing half-created container ${CTID}"
    pct stop "$CTID" >/dev/null 2>&1 || true
    pct destroy "$CTID" --purge >/dev/null 2>&1 || true
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

# ---------------------------------------------------------------- helpers
ask() { # ask <title> <prompt> <default>
  whiptail --backtitle "$BT" --title "$1" --inputbox "$2" 9 70 "$3" 3>&1 1>&2 2>&3
}

# Writes shell-quoted KEY=value lines (safe to `source` inside the container).
write_env() { # write_env <file> KEY...
  local file=$1 key
  shift
  : > "$file"
  for key in "$@"; do printf '%s=%q\n' "$key" "${!key}" >> "$file"; done
}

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

# Lets the container use /dev/net/tun (needed by Tailscale). Returns 0 if changed.
enable_tun() {
  local conf="/etc/pve/lxc/${1}.conf"
  grep -q 'dev/net/tun' "$conf" && return 1
  {
    echo "lxc.cgroup2.devices.allow: c 10:200 rwm"
    echo "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
  } >> "$conf"
  return 0
}

# Claude Desktop uses the TPM (security chip) to link this computer to threads.
has_tpm() { # has_tpm <ctid>: is the host's TPM already passed through?
  local cfg
  cfg="$(pct config "$1")"
  [[ "$cfg" == *"$TPM_DEV"* ]]
}

# Lets the container's Claude user open the host's TPM. Applies on the next
# start. Returns 0 if changed; never fatal, because Claude also runs without it.
enable_tpm() { # enable_tpm <ctid> <uid> <gid> (IDs as seen in the container)
  local cfg n=0
  has_tpm "$1" && return 1
  cfg="$(pct config "$1")"
  while grep -q "^dev${n}:" <<<"$cfg"; do n=$((n + 1)); done
  if ! pct set "$1" "--dev${n}" "${TPM_DEV},uid=${2},gid=${3},mode=0660" >/dev/null; then
    msg_warn "Could not give the container access to the TPM (it may need a newer Proxmox VE). Continuing without it."
    return 1
  fi
}

wait_for_network() {
  # shellcheck disable=SC2016  # runs inside the container
  pct exec "$1" -- bash -c 'for _ in $(seq 1 90); do getent hosts deb.debian.org >/dev/null && exit 0; sleep 2; done; exit 1'
}

# Runs the setup inside the container, showing only a progress line.
run_setup() { # run_setup <ctid> [--update]
  local ctid=$1
  shift
  if pct exec "$ctid" -- /usr/local/sbin/claude-vm-setup "$@" >/dev/null 2>&1; then
    return 0
  fi
  msg_error "Setup inside the container failed. Last lines of the log:"
  pct exec "$ctid" -- tail -n 25 /var/log/claude-vm-setup.log || true
  return 1
}

ct_ip() {
  pct exec "$1" -- hostname -I 2>/dev/null | awk '{print $1}'
}

# ---------------------------------------------------------------- pre-checks
header
[[ $EUID -eq 0 ]] || { msg_error "Run this script as root on the Proxmox VE host."; exit 1; }
command -v pct >/dev/null 2>&1 || { msg_error "This does not look like a Proxmox VE host (pct not found)."; exit 1; }
[[ "$(dpkg --print-architecture)" == "amd64" ]] || { msg_error "Only amd64 Proxmox hosts are supported."; exit 1; }
command -v whiptail >/dev/null 2>&1 || apt-get install -y whiptail >/dev/null

TPM_PROMPT="Give Claude access to this server's TPM (security chip)?\n\nClaude uses it to link this computer to threads. Choose No if the server uses its TPM to unlock encrypted disks."

# ---------------------------------------------------------------- update mode
pick_ct() { # pick_ct <prompt>: prints the chosen Claude container ID
  local -a menu=()
  local id name
  while read -r id name; do
    if pct config "$id" 2>/dev/null | grep -q "$MARKER"; then
      menu+=("$id" "$name")
    fi
  done < <(pct list | awk 'NR>1 {print $1, $NF}')
  if [[ ${#menu[@]} -eq 0 ]]; then
    msg_error "No Claude Desktop containers were found on this node." >&2
    exit 1
  fi
  whiptail --backtitle "$BT" --title "$APP" --menu "$1" 16 64 6 "${menu[@]}" 3>&1 1>&2 2>&3
}

reset_password() {
  local uid ip port
  uid=$(pick_ct "Which container's login password should be reset?") || exit 0
  [[ "$(pct status "$uid" | awk '{print $2}')" == "running" ]] || pct start "$uid"
  wait_for_network "$uid"
  pct exec "$uid" -- claude-vm-passwd
  ip=$(ct_ip "$uid")
  port=$(pct exec "$uid" -- grep -oP "^WEB_PORT='?\K[0-9]+" /etc/claude-vm/settings.env 2>/dev/null || true)
  msg_ok "Password cleared. Open https://${ip:-<container-ip>}:${port:-8484}/ and choose a new one."
  exit 0
}

update_existing() {
  local uid user ids add_tpm="no" reboot="no"
  uid=$(pick_ct "Which container should be updated?") || exit 0

  TS_AUTHKEY=$(whiptail --backtitle "$BT" --title "Tailscale (optional)" --passwordbox \
    "To join your tailnet now, paste a Tailscale auth key. Leave empty to skip." 10 70 3>&1 1>&2 2>&3) || exit 0

  if [[ -c "$TPM_DEV" ]] && ! has_tpm "$uid" &&
    whiptail --backtitle "$BT" --title "TPM" --yesno "$TPM_PROMPT\n\nThis restarts the container." 14 74; then
    add_tpm="yes"
  fi

  if [[ -n "$TS_AUTHKEY" ]] && enable_tun "$uid"; then
    reboot="yes"
  fi
  if [[ "$(pct status "$uid" | awk '{print $2}')" != "running" ]]; then
    pct start "$uid"
    [[ "$add_tpm" == "yes" ]] || reboot="no"  # this start already applied it
  fi
  if [[ "$add_tpm" == "yes" ]]; then
    # shellcheck disable=SC2016  # runs inside the container
    user=$(pct exec "$uid" -- bash -c '. /etc/claude-vm/settings.env 2>/dev/null; echo "${DESKTOP_USER:-claude}"')
    ids=$(pct exec "$uid" -- bash -c 'id -u "$1" && id -g "$1"' _ "$user" | tr '\n' ' ') || ids="1000 1000"
    # shellcheck disable=SC2086  # two numbers: uid and gid
    if enable_tpm "$uid" $ids; then reboot="yes"; fi
  fi
  if [[ "$reboot" == "yes" ]]; then
    msg_info "Restarting the container to apply the new device access"
    pct reboot "$uid" >/dev/null 2>&1 || { pct stop "$uid" && pct start "$uid"; }
  fi
  wait_for_network "$uid"

  WORK_DIR="$(mktemp -d)"
  get_guest_setup "${WORK_DIR}/claude-vm-setup"
  pct push "$uid" "${WORK_DIR}/claude-vm-setup" /usr/local/sbin/claude-vm-setup --perms 0755
  if [[ -n "$TS_AUTHKEY" ]]; then
    write_env "${WORK_DIR}/secrets" TS_AUTHKEY
    pct push "$uid" "${WORK_DIR}/secrets" /root/.claude-vm-secrets --perms 0600
  fi
  msg_info "Updating Debian, Claude Desktop and the setup (a few minutes)"
  run_setup "$uid" --update
  msg_ok "Container ${uid} is up to date. Quit and reopen Claude (or restart the container) to load a new version."
  exit 0
}

ACTION=$(whiptail --backtitle "$BT" --title "$APP" --menu \
  "Claude Desktop (official Linux beta) running as a service. Open its address and the browser tab is just Claude.\n\nWhat would you like to do?" 16 74 3 \
  "new" "Create a new Claude container" \
  "update" "Update or repair an existing one" \
  "password" "Reset the web login password" 3>&1 1>&2 2>&3) || exit 0
[[ "$ACTION" == "update" ]] && update_existing
[[ "$ACTION" == "password" ]] && reset_password

# ---------------------------------------------------------------- settings
CTID="$(pvesh get /cluster/nextid)"
HN="claude"
CORES="2"
RAM="4096"
DISK="12"
BRIDGE="vmbr0"
VLAN=""
IP="dhcp"
GW=""
TAGS="claude;ai"
DESKTOP_USER="claude"
GEOMETRY="1920x1080"
AUTO_UPDATE="yes"
DEV_TOOLS="no"
TS_AUTHKEY=""
WEB_PORT="8484"
TPM="no"
[[ -c "$TPM_DEV" ]] && TPM="yes"
HOST_FOLDER=""
MOUNT_TYPE="none"
MOUNT_SOURCE=""
SMB_USER=""

if whiptail --backtitle "$BT" --title "Settings" --yesno \
  "Use default settings?\n\n  Container ID: ${CTID}\n  Hostname: ${HN}\n  CPU: ${CORES} cores   RAM: ${RAM} MiB   Disk: ${DISK} GB\n  Network: ${BRIDGE}, DHCP\n  Tags: ${TAGS}\n  Web page: https://<ip>:${WEB_PORT}/\n  Nightly updates: on\n  TPM access: ${TPM}\n  Claude Code CLI + dev tools: off\n  Tailscale / shared folder: off (set in Advanced)" \
  21 70 --yes-button "Default" --no-button "Advanced"; then
  :
else
  CTID=$(ask "Container ID" "Container ID" "$CTID") || exit 0
  HN=$(ask "Hostname" "Hostname" "$HN") || exit 0
  CORES=$(ask "CPU" "CPU cores" "$CORES") || exit 0
  RAM=$(ask "Memory" "RAM in MiB (4096 recommended, 3072 minimum)" "$RAM") || exit 0
  DISK=$(ask "Disk" "Disk size in GB" "$DISK") || exit 0
  BRIDGE=$(ask "Network" "Bridge" "$BRIDGE") || exit 0
  VLAN=$(ask "VLAN" "VLAN tag (leave empty for none)" "$VLAN") || exit 0
  IP=$(ask "IP address" "dhcp, or a static address with prefix, e.g. 192.168.1.50/24" "$IP") || exit 0
  if [[ "$IP" != "dhcp" ]]; then
    GW=$(ask "Gateway" "Gateway, e.g. 192.168.1.1" "") || exit 0
  fi
  TAGS=$(ask "Tags" "Proxmox tags, separated by ;" "$TAGS") || exit 0
  WEB_PORT=$(ask "Web port" "Port for the web page (https://<ip>:PORT/)" "$WEB_PORT") || exit 0
  if whiptail --backtitle "$BT" --title "Updates" --yesno \
    "Install Debian and Claude Desktop updates automatically every night (around 4 AM)?" 9 70; then
    AUTO_UPDATE="yes"
  else
    AUTO_UPDATE="no"
  fi
  if whiptail --backtitle "$BT" --title "Dev tools" --defaultno --yesno \
    "Also install the Claude Code CLI plus git, Node.js, Python and build tools?\n\nOnly needed if you want Claude Code to build software in this container. Uses about 1 GB more disk." 11 74; then
    DEV_TOOLS="yes"
  else
    DEV_TOOLS="no"
  fi
  if [[ "$TPM" == "yes" ]] && ! whiptail --backtitle "$BT" --title "TPM" --yesno "$TPM_PROMPT" 12 74; then
    TPM="no"
  fi
  TS_AUTHKEY=$(whiptail --backtitle "$BT" --title "Tailscale (optional)" --passwordbox \
    "Paste a Tailscale auth key to reach Claude from anywhere without opening ports.\nCreate one at login.tailscale.com > Settings > Keys. Leave empty to skip." 11 74 3>&1 1>&2 2>&3) || exit 0
  HOST_FOLDER=$(ask "Shared folder (optional)" "Folder on this Proxmox host to show as ~/Projects (e.g. /mnt/pve/nas/projects). Leave empty to skip." "") || exit 0
fi

[[ "$CTID" =~ ^[0-9]+$ ]] || { msg_error "Container ID must be a number."; exit 1; }
if pct status "$CTID" >/dev/null 2>&1 || qm status "$CTID" >/dev/null 2>&1; then
  msg_error "ID ${CTID} is already in use."
  exit 1
fi
DISK="${DISK%G}"
[[ "$DISK" =~ ^[0-9]+$ && "$DISK" -ge 8 ]] || { msg_error "Disk must be at least 8 GB."; exit 1; }
TAGS="$(tr 'A-Z,' 'a-z;' <<<"$TAGS" | tr ' ' ';' | tr -cd 'a-z0-9_;+.-' | sed 's/;;*/;/g; s/^;//; s/;$//')"
[[ -n "$TAGS" ]] || TAGS="claude"
[[ "$WEB_PORT" =~ ^[0-9]+$ && "$WEB_PORT" -ge 1 && "$WEB_PORT" -le 65535 && "$WEB_PORT" != "8443" ]] ||
  { msg_error "Web port must be 1-65535 (8443 is used by the Tailscale address)."; exit 1; }
if [[ -n "$HOST_FOLDER" ]]; then
  [[ -d "$HOST_FOLDER" ]] || { msg_error "Host folder ${HOST_FOLDER} does not exist."; exit 1; }
  MOUNT_TYPE="bind"
  MOUNT_SOURCE="$HOST_FOLDER"
fi

pick_storage() { # pick_storage <content> <title>
  local content=$1 title=$2 line
  local -a menu=()
  while read -r line; do
    menu+=("$(awk '{print $1}' <<<"$line")" "$(awk '{printf "%s · %.1fG free", $2, $6/1024/1024}' <<<"$line")" "OFF")
  done < <(pvesm status -content "$content" 2>/dev/null | awk 'NR>1')
  if [[ ${#menu[@]} -eq 0 ]]; then
    msg_error "No storage for ${content} was found."
    exit 1
  elif [[ ${#menu[@]} -eq 3 ]]; then
    echo "${menu[0]}"
  else
    menu[2]="ON"
    whiptail --backtitle "$BT" --title "$title" --radiolist "Choose storage" 16 64 6 "${menu[@]}" 3>&1 1>&2 2>&3
  fi
}
TEMPLATE_STORAGE=$(pick_storage vztmpl "Template storage") || exit 0
STORAGE=$(pick_storage rootdir "Container storage") || exit 0
msg_ok "Using ${BL}${STORAGE}${CL} for the container"

# ---------------------------------------------------------------- template
msg_info "Finding the Debian 13 container template"
pveam update >/dev/null 2>&1 || true
TEMPLATE=$(pveam available --section system 2>/dev/null | awk '{print $2}' | grep -E '^debian-13-standard_.*_amd64\.tar\.(zst|xz|gz)$' | sort -V | tail -1 || true)
[[ -n "$TEMPLATE" ]] || { msg_error "Could not find a Debian 13 template (pveam available)."; exit 1; }
if ! pveam list "$TEMPLATE_STORAGE" 2>/dev/null | grep -q "$TEMPLATE"; then
  msg_info "Downloading ${TEMPLATE}"
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE" >/dev/null
fi
msg_ok "Template ${TEMPLATE}"

# ---------------------------------------------------------------- container
NET="name=eth0,bridge=${BRIDGE}"
if [[ "$IP" == "dhcp" ]]; then NET+=",ip=dhcp"; else NET+=",ip=${IP}"; [[ -n "$GW" ]] && NET+=",gw=${GW}"; fi
[[ -n "$VLAN" ]] && NET+=",tag=${VLAN}"

msg_info "Creating container ${CTID} (${HN})"
pct create "$CTID" "${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE}" \
  --hostname "$HN" \
  --description "Claude Desktop in your browser: https://<ip>:${WEB_PORT}/ · https://github.com/BitAndCopper/${MARKER}" \
  --tags "$TAGS" \
  --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "${STORAGE}:${DISK}" \
  --net0 "$NET" \
  --ostype debian --unprivileged 1 --features nesting=1 \
  --timezone host \
  --onboot 1 >/dev/null
CT_CREATED="yes"
[[ -n "$HOST_FOLDER" ]] && pct set "$CTID" --mp0 "${HOST_FOLDER},mp=/mnt/projects" >/dev/null
[[ -n "$TS_AUTHKEY" ]] && { enable_tun "$CTID" || true; }
# The setup creates Claude's user first, so it gets uid/gid 1000.
[[ "$TPM" == "yes" ]] && { enable_tpm "$CTID" 1000 1000 || true; }
msg_ok "Created container ${CTID}"

msg_info "Starting container and waiting for network"
pct start "$CTID"
wait_for_network "$CTID" || { msg_error "The container has no internet access. Check the bridge/IP settings."; exit 1; }
msg_ok "Container is online"

# ---------------------------------------------------------------- install
WORK_DIR="$(mktemp -d)"
get_guest_setup "${WORK_DIR}/claude-vm-setup"
TAILSCALE="no"
[[ -n "$TS_AUTHKEY" ]] && TAILSCALE="yes"
umask 077
SMB_PASSWORD=""
write_env "${WORK_DIR}/secrets" TS_AUTHKEY SMB_PASSWORD
umask 022
write_env "${WORK_DIR}/settings.env" DESKTOP_USER GEOMETRY AUTO_UPDATE DEV_TOOLS TAILSCALE MOUNT_TYPE MOUNT_SOURCE SMB_USER WEB_PORT

pct exec "$CTID" -- mkdir -p /etc/claude-vm
pct push "$CTID" "${WORK_DIR}/claude-vm-setup" /usr/local/sbin/claude-vm-setup --perms 0755
pct push "$CTID" "${WORK_DIR}/settings.env" /etc/claude-vm/settings.env --perms 0644
pct push "$CTID" "${WORK_DIR}/secrets" /root/.claude-vm-secrets --perms 0600
rm -f "${WORK_DIR}/secrets"

msg_info "Installing Claude Desktop (about 3-8 minutes)"
run_setup "$CTID"
CT_CREATED="no"  # from here on, never auto-delete the container
msg_ok "Claude Desktop is installed and running"

# ---------------------------------------------------------------- summary
CT_IP="$(ct_ip "$CTID" || true)"
echo
echo -e "${BOLD}${GN}${APP} is ready${CL}"
echo -e "  Open      : ${BL}https://${CT_IP:-<container-ip>}:${WEB_PORT}/${CL}"
echo -e "  Container : ${CTID} (${HN})"
echo
echo -e "  ${YW}Open the link. Your browser warns about the self-signed certificate once;"
echo -e "  accept it. The first visit asks you to create your password, then you"
echo -e "  sign in to Claude in the window that opens.${CL}"
if [[ -n "$TS_AUTHKEY" ]]; then
  echo -e "  Tailscale : ${BL}https://${HN}.<your-tailnet>.ts.net:8443/${CL} (needs MagicDNS + HTTPS on in Tailscale)"
fi
if [[ -n "$HOST_FOLDER" ]]; then
  echo -e "  Projects  : ${BL}${HOST_FOLDER}${CL} → ~/Projects"
  echo -e "              If Claude can't write there, run on the host: ${BL}chown -R 101000:101000 ${HOST_FOLDER}${CL}"
fi
echo -e "  Update    : run this script again and pick ${BL}Update${CL}"
echo
