#!/usr/bin/env bash
# ==============================================================================
# Claude Desktop VM - guest setup (runs INSIDE the VM, as root)
#
# First boot (claude-vm-setup.service) or update (`claude-vm-setup --update`,
# pushed by `claude-desktop-vm.sh` -> "Update an existing VM"). Safe to re-run.
#
#   * desktop user, XFCE inside TigerVNC (localhost only)
#   * browser access: noVNC behind nginx (HTTPS + password)
#   * Claude Desktop (official Anthropic apt repo), autostarted
#   * optional: Claude Code CLI + dev tools, nightly updates, Tailscale,
#     NAS folder (SMB/NFS) mounted as ~/Projects
#   * Cowork prerequisites (KVM / vhost_vsock)
#
# Settings : /etc/claude-vm/settings.env   (written by the Proxmox script)
# Secrets  : /root/.claude-vm-secrets       (one-shot, deleted after use)
# Log      : /var/log/claude-vm-setup.log
# License  : MIT
# ==============================================================================
set -Eeuo pipefail

LOG=/var/log/claude-vm-setup.log
DONE_MARK=/var/lib/claude-vm-setup.done
STATUS_FILE=/etc/claude-vm-status
CONF_DIR=/etc/claude-vm
SETTINGS_FILE="$CONF_DIR/settings.env"
SECRETS_FILE=/root/.claude-vm-secrets
LEGACY_SECRET_FILE=/root/.claude-vm-password
ANTHROPIC_KEY_FPR="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
MOUNT_POINT=/mnt/projects

MODE="firstboot"
[[ "${1:-}" == "--update" ]] && MODE="update"

exec > >(tee -a "$LOG") 2>&1
trap 'echo "[claude-vm-setup] FAILED at line $LINENO: $BASH_COMMAND"; echo "FAILED" > "$STATUS_FILE"' ERR

log() { echo "[claude-vm-setup] $(date '+%F %T') $*"; }

if [[ "$MODE" == "firstboot" && -f "$DONE_MARK" ]]; then
  log "Setup already completed, nothing to do."
  exit 0
fi
log "Starting (${MODE})"
echo "INSTALLING" > "$STATUS_FILE"

# ------------------------------------------------------------------------------
# Settings (defaults, then saved settings, then values from the environment)
# ------------------------------------------------------------------------------
DESKTOP_USER="claude"
GEOMETRY="1920x1080"
AUTO_UPDATE="yes"
DEV_TOOLS="yes"
TAILSCALE="no"
MOUNT_TYPE="none"
MOUNT_SOURCE=""
SMB_USER=""
install -d -m 0755 "$CONF_DIR"
# shellcheck disable=SC1090
[[ -f "$SETTINGS_FILE" ]] && source "$SETTINGS_FILE"

PASSWORD=""
TS_AUTHKEY=""
SMB_PASSWORD=""
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$SECRETS_FILE"
elif [[ -s "$LEGACY_SECRET_FILE" ]]; then
  PASSWORD="$(cat "$LEGACY_SECRET_FILE")"
fi

save_settings() {
  cat > "$SETTINGS_FILE" <<EOF
# Claude Desktop VM settings. Edit, then run: sudo claude-vm-setup --update
DESKTOP_USER=${DESKTOP_USER@Q}
GEOMETRY=${GEOMETRY@Q}
AUTO_UPDATE=${AUTO_UPDATE@Q}
DEV_TOOLS=${DEV_TOOLS@Q}
TAILSCALE=${TAILSCALE@Q}
MOUNT_TYPE=${MOUNT_TYPE@Q}
MOUNT_SOURCE=${MOUNT_SOURCE@Q}
SMB_USER=${SMB_USER@Q}
EOF
  chmod 0644 "$SETTINGS_FILE"
}
save_settings

export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Adds an Anthropic apt repo after checking the signing key fingerprint.
add_anthropic_repo() { # <name> <key-url> <keyring-path> <deb-line>
  local name=$1 key_url=$2 keyring=$3 deb_line=$4 fprs
  install -d -m 0755 "$(dirname "$keyring")"
  curl -fsSL -o "$keyring" "$key_url"
  fprs="$(gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '/^fpr:/ {print $10}')"
  if [[ "$fprs" != "$ANTHROPIC_KEY_FPR" ]]; then
    log "Signing key fingerprint mismatch for ${name} (got: ${fprs:-none}), refusing to continue"
    rm -f "$keyring"
    return 1
  fi
  echo "$deb_line" > "/etc/apt/sources.list.d/${name}.list"
}

# ------------------------------------------------------------------------------
# Wait for cloud-init (network, disk growth) and for working DNS
# ------------------------------------------------------------------------------
if [[ "$MODE" == "firstboot" ]] && command -v cloud-init >/dev/null 2>&1; then
  log "Waiting for cloud-init to finish"
  timeout 900 cloud-init status --wait >/dev/null 2>&1 || true
fi

log "Waiting for network"
for _ in $(seq 1 120); do
  if getent hosts deb.debian.org >/dev/null 2>&1 && getent hosts downloads.claude.ai >/dev/null 2>&1; then
    break
  fi
  sleep 5
done

# ------------------------------------------------------------------------------
# Base system
# ------------------------------------------------------------------------------
log "Installing base packages"
"${APT[@]}" update
"${APT[@]}" install qemu-guest-agent curl gnupg ca-certificates openssl sudo
systemctl enable --now qemu-guest-agent || true

# ------------------------------------------------------------------------------
# Desktop user
# ------------------------------------------------------------------------------
if ! id "$DESKTOP_USER" >/dev/null 2>&1; then
  log "Creating user $DESKTOP_USER"
  useradd -m -s /bin/bash "$DESKTOP_USER"
  if [[ -z "$PASSWORD" ]]; then
    log "No password handed over by the installer, generating one (see /root/claude-vm-password.txt)"
    PASSWORD="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16)"
    printf '%s\n' "$PASSWORD" > /root/claude-vm-password.txt
    chmod 0600 /root/claude-vm-password.txt
  fi
fi
[[ -n "$PASSWORD" ]] && echo "${DESKTOP_USER}:${PASSWORD}" | chpasswd
usermod -aG sudo "$DESKTOP_USER"
DESKTOP_UID="$(id -u "$DESKTOP_USER")"
DESKTOP_GID="$(id -g "$DESKTOP_USER")"
DESKTOP_HOME="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"

# ------------------------------------------------------------------------------
# Desktop (XFCE in TigerVNC) + browser access (noVNC + nginx)
# ------------------------------------------------------------------------------
log "Installing XFCE desktop, TigerVNC, noVNC and nginx"
"${APT[@]}" install --no-install-recommends \
  xfce4 xfce4-terminal xfce4-notifyd thunar mousepad \
  dbus-x11 at-spi2-core xdg-utils xauth x11-xserver-utils \
  tigervnc-standalone-server \
  novnc websockify nginx \
  gnome-keyring libsecret-1-0 \
  firefox-esr \
  fonts-dejavu fonts-noto-core fonts-noto-color-emoji \
  adwaita-icon-theme elementary-xfce-icon-theme

# Desktop session launcher: a virtual X display (TigerVNC, localhost only) with
# XFCE and an unlocked keyring so Claude Desktop can keep you signed in.
cat > /usr/local/bin/claude-vm-session <<'EOF'
#!/usr/bin/env bash
# Starts the always-on desktop on display :1 (VNC port 5901, localhost only).
set -u
GEOMETRY="${GEOMETRY:-1920x1080}"
export DISPLAY=:1
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_SESSION_TYPE=x11
export XDG_CURRENT_DESKTOP=XFCE
export XDG_SESSION_DESKTOP=xfce
export PATH="$HOME/.local/bin:$PATH"

rm -f /tmp/.X1-lock /tmp/.X11-unix/X1 2>/dev/null || true
Xtigervnc :1 \
  -geometry "$GEOMETRY" -depth 24 \
  -rfbport 5901 -localhost \
  -SecurityTypes None \
  -AlwaysShared -AcceptSetDesktopSize \
  -desktop "Claude Desktop" &
XPID=$!
trap 'kill $XPID 2>/dev/null' EXIT

for _ in $(seq 1 100); do
  [[ -S /tmp/.X11-unix/X1 ]] && break
  sleep 0.2
done

# Keyring: the login keyring has an empty password so it can be unlocked
# without a console login (the VM is protected by the web password instead).
exec dbus-run-session -- bash -c '
  eval "$(printf "" | gnome-keyring-daemon --replace --unlock --components=secrets,pkcs11 2>/dev/null)"
  export GNOME_KEYRING_CONTROL
  exec startxfce4
'
EOF
chmod 0755 /usr/local/bin/claude-vm-session

cat > /etc/systemd/system/claude-vm-desktop.service <<EOF
[Unit]
Description=Claude Desktop VM - always-on desktop session (TigerVNC :1)
After=network-online.target systemd-user-sessions.service user@${DESKTOP_UID}.service remote-fs.target
Wants=network-online.target

[Service]
User=${DESKTOP_USER}
Environment=GEOMETRY=${GEOMETRY}
WorkingDirectory=${DESKTOP_HOME}
ExecStart=/usr/local/bin/claude-vm-session
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/claude-vm-websockify.service <<'EOF'
[Unit]
Description=Claude Desktop VM - websockify bridge for noVNC
After=claude-vm-desktop.service

[Service]
DynamicUser=yes
ExecStart=/usr/bin/websockify 127.0.0.1:6080 127.0.0.1:5901
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

# Lingering gives the user a runtime dir (/run/user/UID) without a login.
loginctl enable-linger "$DESKTOP_USER" || true

# XFCE / autostart tweaks for the desktop user
install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" \
  "$DESKTOP_HOME/.config" "$DESKTOP_HOME/.config/autostart" \
  "$DESKTOP_HOME/.local" "$DESKTOP_HOME/.local/share" "$DESKTOP_HOME/Desktop"

cat > "$DESKTOP_HOME/.config/autostart/claude-desktop.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Claude
Comment=Start Claude Desktop when the VM desktop starts
Exec=claude-desktop
X-GNOME-Autostart-enabled=true
EOF

# Nothing in this VM should lock or blank the screen.
for item in xfce4-screensaver light-locker xscreensaver; do
  cat > "$DESKTOP_HOME/.config/autostart/${item}.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=${item}
Hidden=true
EOF
done

cat > "$DESKTOP_HOME/Desktop/Claude.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Claude
Exec=claude-desktop
Icon=claude-desktop
Terminal=false
EOF
chmod +x "$DESKTOP_HOME/Desktop/Claude.desktop"
chown -R "$DESKTOP_USER:$DESKTOP_USER" "$DESKTOP_HOME/.config" "$DESKTOP_HOME/.local" "$DESKTOP_HOME/Desktop"

# ------------------------------------------------------------------------------
# nginx: HTTPS + password in front of noVNC
# ------------------------------------------------------------------------------
log "Configuring HTTPS web access"
if [[ ! -f "$CONF_DIR/tls.key" ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$CONF_DIR/tls.key" -out "$CONF_DIR/tls.crt" \
    -subj "/CN=$(hostname)" -addext "subjectAltName=DNS:$(hostname)" >/dev/null 2>&1
  chmod 0600 "$CONF_DIR/tls.key"
fi

# Cookie that guards the websocket (some browsers do not resend basic-auth
# credentials on websocket upgrades; cookies always work).
if [[ ! -s "$CONF_DIR/ws-token" ]]; then
  openssl rand -hex 32 > "$CONF_DIR/ws-token"
  chmod 0600 "$CONF_DIR/ws-token"
fi
WS_TOKEN="$(cat "$CONF_DIR/ws-token")"

if [[ -n "$PASSWORD" || ! -s "$CONF_DIR/htpasswd" ]]; then
  if [[ -z "$PASSWORD" ]]; then
    PASSWORD="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16)"
    printf '%s\n' "$PASSWORD" > /root/claude-vm-password.txt
    chmod 0600 /root/claude-vm-password.txt
    echo "${DESKTOP_USER}:${PASSWORD}" | chpasswd
    log "Generated a new web password (see /root/claude-vm-password.txt)"
  fi
  printf '%s:%s\n' "$DESKTOP_USER" "$(openssl passwd -apr1 "$PASSWORD")" > "$CONF_DIR/htpasswd"
fi
chown root:www-data "$CONF_DIR/htpasswd"
chmod 0640 "$CONF_DIR/htpasswd"

NOVNC_ROOT=/usr/share/novnc
cat > /etc/nginx/sites-available/claude-vm <<EOF
# Managed by claude-vm-setup. Browser access to the Claude Desktop VM.
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;

    ssl_certificate     ${CONF_DIR}/tls.crt;
    ssl_certificate_key ${CONF_DIR}/tls.key;
    ssl_protocols       TLSv1.2 TLSv1.3;

    root ${NOVNC_ROOT};
    index vnc.html;

    auth_basic           "Claude Desktop VM";
    auth_basic_user_file ${CONF_DIR}/htpasswd;

    location = / {
        add_header Set-Cookie "claudevm=${WS_TOKEN}; Path=/; Secure; HttpOnly; SameSite=Strict" always;
        return 302 /vnc.html?autoconnect=true&resize=remote&reconnect=true&reconnect_delay=2000&path=websockify;
    }

    location / {
        add_header Set-Cookie "claudevm=${WS_TOKEN}; Path=/; Secure; HttpOnly; SameSite=Strict" always;
        try_files \$uri \$uri/ =404;
    }

    location /websockify {
        auth_basic off;
        if (\$cookie_claudevm != "${WS_TOKEN}") {
            return 401;
        }
        proxy_pass http://127.0.0.1:6080;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 1d;
        proxy_send_timeout 1d;
        proxy_buffering off;
    }
}
EOF
chmod 0640 /etc/nginx/sites-available/claude-vm
chown root:www-data /etc/nginx/sites-available/claude-vm
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/claude-vm /etc/nginx/sites-enabled/claude-vm
nginx -t

# ------------------------------------------------------------------------------
# Claude Desktop (official Anthropic apt repository)
# ------------------------------------------------------------------------------
log "Adding Anthropic's Claude Desktop apt repository"
add_anthropic_repo claude-desktop \
  "https://downloads.claude.ai/claude-desktop/key.asc" \
  /usr/share/keyrings/claude-desktop-archive-keyring.asc \
  "deb [arch=amd64,arm64 signed-by=/usr/share/keyrings/claude-desktop-archive-keyring.asc] https://downloads.claude.ai/claude-desktop/apt/stable stable main"

# ------------------------------------------------------------------------------
# Claude Code CLI + developer tools (optional)
# ------------------------------------------------------------------------------
EXTRA_PKGS=()
if [[ "$DEV_TOOLS" == "yes" ]]; then
  log "Adding Anthropic's Claude Code apt repository (stable channel)"
  add_anthropic_repo claude-code \
    "https://downloads.claude.ai/keys/claude-code.asc" \
    /etc/apt/keyrings/claude-code.asc \
    "deb [signed-by=/etc/apt/keyrings/claude-code.asc] https://downloads.claude.ai/claude-code/apt/stable stable main"
  EXTRA_PKGS+=(claude-code git build-essential python3 python3-pip python3-venv pipx
    nodejs npm ripgrep fd-find jq unzip zip tmux htop tree openssh-client)
fi

log "Installing Claude Desktop (with Cowork dependencies) ${EXTRA_PKGS[*]:+and dev tools}"
"${APT[@]}" update
"${APT[@]}" install claude-desktop "${EXTRA_PKGS[@]}"
[[ "$MODE" == "update" ]] && "${APT[@]}" full-upgrade && "${APT[@]}" autoremove

# Cowork runs its tasks in a nested QEMU/KVM VM: needs /dev/kvm + vhost_vsock.
log "Preparing Cowork (KVM / vhost_vsock)"
usermod -aG kvm "$DESKTOP_USER" || true
echo vhost_vsock > /etc/modules-load.d/vhost_vsock.conf
modprobe vhost_vsock 2>/dev/null || log "vhost_vsock could not be loaded now (will retry on next boot)"
if [[ ! -e /dev/kvm ]]; then
  log "WARNING: /dev/kvm is missing. Cowork needs CPU type 'host' and nested virtualization on the Proxmox host."
fi

# ------------------------------------------------------------------------------
# Projects folder: local, or a NAS share (SMB / NFS)
# ------------------------------------------------------------------------------
sed -i '/# claude-vm-projects$/d' /etc/fstab
if [[ "$MOUNT_TYPE" == "smb" || "$MOUNT_TYPE" == "nfs" ]] && [[ -n "$MOUNT_SOURCE" ]]; then
  log "Mounting ${MOUNT_TYPE} share ${MOUNT_SOURCE} at ${MOUNT_POINT}"
  install -d -m 0755 "$MOUNT_POINT"
  if [[ "$MOUNT_TYPE" == "smb" ]]; then
    "${APT[@]}" install cifs-utils
    if [[ -n "$SMB_PASSWORD" || ! -f "$CONF_DIR/smb-credentials" ]]; then
      printf 'username=%s\npassword=%s\n' "$SMB_USER" "$SMB_PASSWORD" > "$CONF_DIR/smb-credentials"
    fi
    chmod 0600 "$CONF_DIR/smb-credentials"
    MOUNT_SPEC="${MOUNT_SOURCE// /\\040}"
    echo "${MOUNT_SPEC} ${MOUNT_POINT} cifs credentials=${CONF_DIR}/smb-credentials,uid=${DESKTOP_UID},gid=${DESKTOP_GID},file_mode=0664,dir_mode=0775,iocharset=utf8,_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30 0 0 # claude-vm-projects" >> /etc/fstab
  else
    "${APT[@]}" install nfs-common
    echo "${MOUNT_SOURCE} ${MOUNT_POINT} nfs _netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=30 0 0 # claude-vm-projects" >> /etc/fstab
  fi
  systemctl daemon-reload
  systemctl restart remote-fs.target || true
  if ls "$MOUNT_POINT" >/dev/null 2>&1; then
    log "Share mounted"
  else
    log "WARNING: the share did not mount yet. Check the address/credentials in /etc/fstab and ${CONF_DIR}/smb-credentials"
  fi
  if [[ ! -L "$DESKTOP_HOME/Projects" ]]; then
    [[ -d "$DESKTOP_HOME/Projects" ]] && rmdir "$DESKTOP_HOME/Projects" 2>/dev/null || true
    [[ -e "$DESKTOP_HOME/Projects" ]] || ln -s "$MOUNT_POINT" "$DESKTOP_HOME/Projects"
  fi
else
  [[ -L "$DESKTOP_HOME/Projects" ]] && rm -f "$DESKTOP_HOME/Projects"
  install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" "$DESKTOP_HOME/Projects"
fi
chown -h "$DESKTOP_USER:$DESKTOP_USER" "$DESKTOP_HOME/Projects" || true

# ------------------------------------------------------------------------------
# Tailscale (optional)
# ------------------------------------------------------------------------------
if [[ -n "$TS_AUTHKEY" ]] || [[ "$TAILSCALE" == "yes" ]]; then
  if ! command -v tailscale >/dev/null 2>&1; then
    log "Installing Tailscale"
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  systemctl enable --now tailscaled
  if [[ -n "$TS_AUTHKEY" ]]; then
    log "Joining your tailnet"
    tailscale up --auth-key="$TS_AUTHKEY" --hostname="$(hostname)" || log "WARNING: tailscale up failed (expired or used key?)"
  fi
  # Valid HTTPS on the tailnet: https://<hostname>.<tailnet>.ts.net:8443/
  # Needs MagicDNS + HTTPS certificates enabled in the Tailscale admin console.
  timeout 30 tailscale serve --bg --https=8443 https+insecure://127.0.0.1:443 >/dev/null 2>&1 ||
    log "Tailscale HTTPS not set up (enable MagicDNS + HTTPS in the Tailscale admin console, then re-run: sudo claude-vm-setup --update)"
  TAILSCALE="yes"
  save_settings
fi

# ------------------------------------------------------------------------------
# Helper commands + nightly updates
# ------------------------------------------------------------------------------
install -m 0755 "$(readlink -f "$0")" /usr/local/sbin/claude-vm-setup 2>/dev/null || true

cat > /usr/local/sbin/claude-vm-passwd <<EOF
#!/usr/bin/env bash
# Change the password for both the web desktop and the Linux user.
set -euo pipefail
[[ \$EUID -eq 0 ]] || { echo "Run as root (sudo claude-vm-passwd)"; exit 1; }
read -rsp "New password for ${DESKTOP_USER}: " P1; echo
read -rsp "Repeat: " P2; echo
[[ -n "\$P1" && "\$P1" == "\$P2" ]] || { echo "Passwords empty or do not match"; exit 1; }
echo "${DESKTOP_USER}:\$P1" | chpasswd
printf '%s:%s\n' "${DESKTOP_USER}" "\$(openssl passwd -apr1 "\$P1")" > ${CONF_DIR}/htpasswd
chown root:www-data ${CONF_DIR}/htpasswd; chmod 0640 ${CONF_DIR}/htpasswd
systemctl reload nginx
echo "Password updated."
EOF
chmod 0755 /usr/local/sbin/claude-vm-passwd

cat > /usr/local/sbin/claude-vm-update <<'EOF'
#!/usr/bin/env bash
# Update Debian, Claude Desktop and Claude Code. Running apps keep their
# current version until they restart.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
echo "[claude-vm-update] $(date '+%F %T') starting"
"${APT[@]}" update
"${APT[@]}" full-upgrade
"${APT[@]}" autoremove
echo "[claude-vm-update] $(date '+%F %T') done"
if [[ "${1:-}" != "--auto" ]]; then
  echo "Quit and reopen Claude (or run: sudo systemctl restart claude-vm-desktop) to load updates."
fi
EOF
chmod 0755 /usr/local/sbin/claude-vm-update

cat > /etc/systemd/system/claude-vm-update.service <<'EOF'
[Unit]
Description=Claude Desktop VM - nightly updates
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/claude-vm-update --auto
StandardOutput=append:/var/log/claude-vm-update.log
StandardError=append:/var/log/claude-vm-update.log
EOF

cat > /etc/systemd/system/claude-vm-update.timer <<'EOF'
[Unit]
Description=Claude Desktop VM - run updates every night

[Timer]
OnCalendar=*-*-* 04:00
RandomizedDelaySec=45m
Persistent=true

[Install]
WantedBy=timers.target
EOF

cat > /etc/motd <<EOF

  Claude Desktop VM
  -----------------
  Web desktop : https://<this-vm-ip>/   (user: ${DESKTOP_USER})
  Update now  : sudo claude-vm-update       (nightly: ${AUTO_UPDATE})
  Password    : sudo claude-vm-passwd
  Settings    : /etc/claude-vm/settings.env, then sudo claude-vm-setup --update
  Restart GUI : sudo systemctl restart claude-vm-desktop
  Logs        : /var/log/claude-vm-setup.log, /var/log/claude-vm-update.log

EOF

# ------------------------------------------------------------------------------
# Start everything
# ------------------------------------------------------------------------------
log "Starting services"
systemctl daemon-reload
if [[ "$AUTO_UPDATE" == "yes" ]]; then
  systemctl enable --now claude-vm-update.timer
else
  systemctl disable --now claude-vm-update.timer >/dev/null 2>&1 || true
fi
systemctl enable claude-vm-desktop.service claude-vm-websockify.service nginx
# On updates, leave a running desktop alone so open work isn't interrupted.
systemctl start claude-vm-desktop.service
systemctl restart claude-vm-websockify.service
systemctl restart nginx

rm -f "$SECRETS_FILE" "$LEGACY_SECRET_FILE"
touch "$DONE_MARK"
echo "READY" > "$STATUS_FILE"
systemctl disable claude-vm-setup.service >/dev/null 2>&1 || true
log "Setup complete (${MODE}). Open https://<vm-ip>/ in your browser."
