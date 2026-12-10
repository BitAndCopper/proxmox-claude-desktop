#!/usr/bin/env bash
# ==============================================================================
# Claude Desktop VM - first-boot setup (runs INSIDE the VM, as root)
#
# Installed into the Debian cloud image by claude-desktop-vm.sh and started
# once by claude-vm-setup.service. It:
#   * creates the desktop user
#   * installs a light XFCE desktop running inside a TigerVNC server
#   * serves that desktop in the browser with noVNC behind nginx (HTTPS +
#     password)
#   * installs Claude Desktop from Anthropic's official apt repository and
#     starts it automatically in the desktop session
#   * prepares Cowork (KVM / vhost_vsock)
#
# Log: /var/log/claude-vm-setup.log
# License: MIT
# ==============================================================================
set -Eeuo pipefail

LOG=/var/log/claude-vm-setup.log
DONE_MARK=/var/lib/claude-vm-setup.done
SECRET_FILE=/root/.claude-vm-password
CONF_DIR=/etc/claude-vm
DESKTOP_USER="${DESKTOP_USER:-claude}"
GEOMETRY="${GEOMETRY:-1920x1080}"
CLAUDE_KEY_URL="https://downloads.claude.ai/claude-desktop/key.asc"
CLAUDE_KEY_FPR="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
CLAUDE_REPO="https://downloads.claude.ai/claude-desktop/apt/stable"

exec > >(tee -a "$LOG") 2>&1
trap 'echo "[claude-vm-setup] FAILED at line $LINENO: $BASH_COMMAND"; echo "FAILED" > /etc/claude-vm-status' ERR

log() { echo "[claude-vm-setup] $(date '+%F %T') $*"; }

if [[ -f "$DONE_MARK" ]]; then
  log "Setup already completed, nothing to do."
  exit 0
fi

echo "INSTALLING" > /etc/claude-vm-status
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# ------------------------------------------------------------------------------
# Wait for cloud-init (network, disk growth) and for working DNS
# ------------------------------------------------------------------------------
log "Waiting for cloud-init to finish"
if command -v cloud-init >/dev/null 2>&1; then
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
if [[ ! -s "$SECRET_FILE" ]]; then
  log "No password handed over by the installer, generating one"
  openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 16 > "$SECRET_FILE"
fi
PASSWORD="$(cat "$SECRET_FILE")"

if ! id "$DESKTOP_USER" >/dev/null 2>&1; then
  log "Creating user $DESKTOP_USER"
  useradd -m -s /bin/bash "$DESKTOP_USER"
fi
echo "${DESKTOP_USER}:${PASSWORD}" | chpasswd
usermod -aG sudo "$DESKTOP_USER"
DESKTOP_UID="$(id -u "$DESKTOP_USER")"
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
install -d -m 0755 "$CONF_DIR"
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
After=network-online.target systemd-user-sessions.service user@${DESKTOP_UID}.service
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

# Session cookie that guards the websocket (some browsers do not resend
# basic-auth credentials on websocket upgrades, cookies always work).
WS_TOKEN="$(openssl rand -hex 32)"
printf '%s:%s\n' "$DESKTOP_USER" "$(openssl passwd -apr1 "$PASSWORD")" > "$CONF_DIR/htpasswd"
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
KEYRING=/usr/share/keyrings/claude-desktop-archive-keyring.asc
curl -fsSL -o "$KEYRING" "$CLAUDE_KEY_URL"
FPRS="$(gpg --show-keys --with-colons "$KEYRING" 2>/dev/null | awk -F: '/^fpr:/ {print $10}')"
if [[ "$FPRS" != "$CLAUDE_KEY_FPR" ]]; then
  log "Signing key fingerprint mismatch (got: ${FPRS:-none}), refusing to continue"
  rm -f "$KEYRING"
  false
fi
echo "deb [arch=amd64,arm64 signed-by=${KEYRING}] ${CLAUDE_REPO} stable main" \
  > /etc/apt/sources.list.d/claude-desktop.list

log "Installing Claude Desktop (with Cowork dependencies)"
"${APT[@]}" update
"${APT[@]}" install claude-desktop

# Cowork runs its tasks in a nested QEMU/KVM VM: needs /dev/kvm + vhost_vsock.
log "Preparing Cowork (KVM / vhost_vsock)"
usermod -aG kvm "$DESKTOP_USER" || true
echo vhost_vsock > /etc/modules-load.d/vhost_vsock.conf
modprobe vhost_vsock 2>/dev/null || log "vhost_vsock could not be loaded now (will retry on next boot)"
if [[ ! -e /dev/kvm ]]; then
  log "WARNING: /dev/kvm is missing. Cowork needs CPU type 'host' and nested virtualization on the Proxmox host."
fi

# ------------------------------------------------------------------------------
# Helper commands
# ------------------------------------------------------------------------------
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
# Update Debian and Claude Desktop. Restart Claude afterwards to use the new version.
set -euo pipefail
apt-get update
apt-get -y full-upgrade
echo "Done. Quit and reopen Claude (or run: systemctl restart claude-vm-desktop) to load updates."
EOF
chmod 0755 /usr/local/sbin/claude-vm-update

cat > /etc/motd <<EOF

  Claude Desktop VM
  -----------------
  Web desktop : https://<this-vm-ip>/   (user: ${DESKTOP_USER})
  Update      : sudo claude-vm-update
  Password    : sudo claude-vm-passwd
  Restart GUI : sudo systemctl restart claude-vm-desktop
  Setup log   : /var/log/claude-vm-setup.log

EOF

# ------------------------------------------------------------------------------
# Start everything
# ------------------------------------------------------------------------------
log "Starting services"
systemctl daemon-reload
systemctl enable --now claude-vm-desktop.service claude-vm-websockify.service
systemctl enable nginx
systemctl restart nginx

rm -f "$SECRET_FILE"
touch "$DONE_MARK"
echo "READY" > /etc/claude-vm-status
systemctl disable claude-vm-setup.service >/dev/null 2>&1 || true
log "Setup complete. Open https://<vm-ip>/ in your browser."
