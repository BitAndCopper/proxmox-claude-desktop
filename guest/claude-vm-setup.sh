#!/usr/bin/env bash
# ==============================================================================
# Claude Desktop - guest setup (runs INSIDE the LXC container or VM, as root)
#
# Run by the Proxmox scripts on install, or as `claude-vm-setup --update`.
# Safe to re-run.
#
#   * Claude Desktop (official Anthropic apt repo) as the ONLY thing on a
#     virtual screen: no desktop, no taskbar, the window always fills the tab
#   * browser access: a full-window web client behind nginx (HTTPS + password)
#   * optional: Claude Code CLI + dev tools, nightly updates, Tailscale,
#     NAS folder (SMB/NFS) mounted as ~/Projects
#   * Cowork prerequisites (KVM / vhost_vsock) when running in a VM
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
IN_CONTAINER="no"
systemd-detect-virt --container --quiet 2>/dev/null && IN_CONTAINER="yes"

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
WEB_PORT="8484"
install -d -m 0755 "$CONF_DIR"
# shellcheck disable=SC1090
[[ -f "$SETTINGS_FILE" ]] && source "$SETTINGS_FILE"

TS_AUTHKEY=""
SMB_PASSWORD=""
if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$SECRETS_FILE"
fi

save_settings() {
  cat > "$SETTINGS_FILE" <<EOF
# Claude Desktop VM settings. Edit, then run: claude-vm-setup --update
DESKTOP_USER=${DESKTOP_USER@Q}
GEOMETRY=${GEOMETRY@Q}
AUTO_UPDATE=${AUTO_UPDATE@Q}
DEV_TOOLS=${DEV_TOOLS@Q}
TAILSCALE=${TAILSCALE@Q}
MOUNT_TYPE=${MOUNT_TYPE@Q}
MOUNT_SOURCE=${MOUNT_SOURCE@Q}
SMB_USER=${SMB_USER@Q}
WEB_PORT=${WEB_PORT@Q}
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
"${APT[@]}" install curl gnupg ca-certificates openssl sudo python3
if [[ "$IN_CONTAINER" == "no" ]]; then
  "${APT[@]}" install qemu-guest-agent
  systemctl enable --now qemu-guest-agent || true
fi

# ------------------------------------------------------------------------------
# Desktop user
# ------------------------------------------------------------------------------
if ! id "$DESKTOP_USER" >/dev/null 2>&1; then
  log "Creating user $DESKTOP_USER"
  useradd -m -s /bin/bash "$DESKTOP_USER"
fi
# The web login page has its own password, set in the browser on first visit.
# Admin work happens as root (pct enter / qm terminal), so this user has none.
DESKTOP_UID="$(id -u "$DESKTOP_USER")"
DESKTOP_GID="$(id -g "$DESKTOP_USER")"
DESKTOP_HOME="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"

# ------------------------------------------------------------------------------
# Claude-only screen (TigerVNC + kiosk window manager) + browser access
# ------------------------------------------------------------------------------
log "Installing the virtual screen (TigerVNC), web client (noVNC) and nginx"
# Leftovers from the older full-desktop version are removed on update.
if dpkg -s xfce4-session >/dev/null 2>&1; then
  log "Removing the old XFCE desktop"
  "${APT[@]}" purge xfce4 xfce4-session xfce4-panel xfdesktop4 xfce4-terminal xfce4-notifyd thunar mousepad xfwm4 || true
  "${APT[@]}" autoremove
fi
"${APT[@]}" install --no-install-recommends \
  tigervnc-standalone-server novnc websockify nginx \
  matchbox-window-manager x11-xserver-utils xauth dbus-x11 at-spi2-core xdg-utils xdotool \
  gnome-keyring libsecret-1-0 \
  firefox-esr \
  fonts-dejavu fonts-noto-core fonts-noto-color-emoji adwaita-icon-theme

# The session: a virtual screen (localhost only) with a kiosk window manager
# that keeps every window full-screen without borders, and Claude Desktop,
# restarted automatically if it ever quits. Claude keeps its sign-in in a
# keyring without its own password, so it never asks for one (the login page
# protects access).
# Firefox is installed only for the one-time Claude sign-in; it isn't running
# otherwise.
cat > /usr/local/bin/claude-vm-session <<'SESSION'
#!/usr/bin/env bash
set -u
GEOMETRY="${GEOMETRY:-1920x1080}"
export DISPLAY=:1
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_SESSION_TYPE=x11
export PATH="$HOME/.local/bin:$PATH"

rm -f /tmp/.X1-lock /tmp/.X11-unix/X1 2>/dev/null || true
Xtigervnc :1 \
  -geometry "$GEOMETRY" -depth 24 \
  -rfbport 5901 -localhost \
  -SecurityTypes None \
  -AlwaysShared -AcceptSetDesktopSize \
  -desktop "Claude" &
XPID=$!
trap 'kill $XPID 2>/dev/null' EXIT

for _ in $(seq 1 100); do
  [[ -S /tmp/.X11-unix/X1 ]] && break
  sleep 0.2
done

exec dbus-run-session -- bash -c '
  eval "$(gnome-keyring-daemon --start --components=secrets,pkcs11 2>/dev/null)"
  export GNOME_KEYRING_CONTROL
  xsetroot -solid "#262624" 2>/dev/null || true
  matchbox-window-manager -use_titlebar no -use_cursor yes &
  claude-vm-keepvisible &
  while true; do
    claude-desktop --password-store=gnome-libsecret
    sleep 2
  done
'
SESSION
chmod 0755 /usr/local/bin/claude-vm-session

# Safety net: if Claude's window is ever minimised or closed (it keeps running
# in the background), bring it straight back. Running claude-desktop again
# just shows the existing window.
cat > /usr/local/bin/claude-vm-keepvisible <<'KEEP'
#!/usr/bin/env bash
CLASS=com.anthropic.claude
while sleep 2; do
  main=$(pgrep -o -u "$(id -u)" -x claude-desktop) || continue
  age=$(ps -o etimes= -p "$main" 2>/dev/null | tr -d ' ')
  [[ -n "$age" && "$age" -gt 20 ]] || continue          # still starting up
  xdotool search --onlyvisible --class "$CLASS" >/dev/null 2>&1 && continue
  sleep 1
  xdotool search --onlyvisible --class "$CLASS" >/dev/null 2>&1 && continue
  timeout 20 claude-desktop --password-store=gnome-libsecret >/dev/null 2>&1 &
  sleep 5
done
KEEP
chmod 0755 /usr/local/bin/claude-vm-keepvisible

cat > /etc/systemd/system/claude-vm-desktop.service <<EOF
[Unit]
Description=Claude Desktop (virtual screen :1, shown in the browser)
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

install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" \
  "$DESKTOP_HOME/.config" "$DESKTOP_HOME/.local" "$DESKTOP_HOME/.local/share"

# Keyring with no password of its own, so nothing ever pops up asking for one.
# An older password-protected keyring is moved aside.
KEYRINGS="$DESKTOP_HOME/.local/share/keyrings"
install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" -m 0700 "$KEYRINGS"
if [[ -f "$KEYRINGS/login.keyring" ]] && head -c 12 "$KEYRINGS/login.keyring" | grep -q '^GnomeKeyring'; then
  mv "$KEYRINGS/login.keyring" "$KEYRINGS/login.keyring.old-$(date +%s)"
fi
if [[ ! -f "$KEYRINGS/login.keyring" ]]; then
  printf '[keyring]\ndisplay-name=Login\nctime=0\nmtime=0\nlock-on-idle=false\nlock-after=false\n' > "$KEYRINGS/login.keyring"
fi
printf 'login' > "$KEYRINGS/default"
chown "$DESKTOP_USER:$DESKTOP_USER" "$KEYRINGS/login.keyring" "$KEYRINGS/default"
chmod 0600 "$KEYRINGS/login.keyring" "$KEYRINGS/default"
# Old full-desktop autostart entries are not needed any more.
rm -f "$DESKTOP_HOME/.config/autostart/claude-desktop.desktop" \
  "$DESKTOP_HOME/.config/autostart/"{xfce4-screensaver,light-locker,xscreensaver}.desktop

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

# Login page service (password only, like Pi-hole). nginx checks every request
# against it, so nothing is reachable before you sign in. The first visit asks
# you to create the password.
install -d -m 0755 /usr/local/lib/claude-vm
cat > /usr/local/lib/claude-vm/claude-web-auth <<'AUTHPY'
#!/usr/bin/env python3
"""Claude Desktop - web login service.

A login page (password only, like Pi-hole) in front of the Claude screen. On
the very first visit, when no password exists yet, it asks you to create one.
nginx asks GET /_auth on every request (auth_request); this service answers 200
for a valid session cookie and 401 otherwise. Only the Python standard library.

  claude-web-auth serve      run the service (127.0.0.1:6081)
  claude-web-auth reset      forget the password: the next visit asks for a new one
"""
import hashlib
import hmac
import html
import json
import os
import secrets
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

LISTEN = ("127.0.0.1", 6081)
COOKIE = "claude_session"
SESSION_DAYS = 30
ITERATIONS = 310_000
MIN_LENGTH = 8
STATE_DIR = os.environ.get("STATE_DIRECTORY", "/var/lib/claude-web-auth")
HASH_FILE = os.path.join(STATE_DIR, "web-password")
SESSIONS_FILE = os.path.join(STATE_DIR, "sessions.json")

LOCK = threading.Lock()
FAILS = {}  # ip -> [count, first_failure_time]
SESSIONS = {}


def make_hash(password: str) -> str:
    salt = secrets.token_hex(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), ITERATIONS).hex()
    return f"pbkdf2_sha256${ITERATIONS}${salt}${digest}"


def password_is_set() -> bool:
    try:
        return os.path.getsize(HASH_FILE) > 0
    except OSError:
        return False


def check_password(password: str) -> bool:
    try:
        with open(HASH_FILE) as fh:
            _, iters, salt, digest = fh.read().strip().split("$")
    except (OSError, ValueError):
        return False
    test = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), int(iters)).hex()
    return hmac.compare_digest(test, digest)


def write_atomic(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        fh.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def load_sessions() -> dict:
    try:
        with open(SESSIONS_FILE) as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return {}
    now = time.time()
    return {k: v for k, v in data.items() if v > now}


PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Claude · {title}</title><link rel="icon" href="/claude-icon.png">
<style>
  :root {{ color-scheme: dark; }}
  html, body {{ height: 100%; margin: 0; }}
  body {{ display: flex; align-items: center; justify-content: center; background: #262624;
         font: 15px/1.4 system-ui, -apple-system, "Segoe UI", sans-serif; color: #e8e6dc; }}
  form {{ width: min(340px, 88vw); background: #30302e; border: 1px solid #3e3e3a; border-radius: 16px;
          padding: 32px 28px 28px; box-shadow: 0 10px 40px rgba(0,0,0,.35); text-align: center; }}
  img {{ width: 56px; height: 56px; }}
  h1 {{ font-size: 20px; font-weight: 600; margin: 14px 0 4px; }}
  p {{ margin: 0 0 22px; color: #a8a69c; font-size: 14px; }}
  input {{ box-sizing: border-box; width: 100%; padding: 11px 13px; border-radius: 10px; border: 1px solid #4a4a45;
           background: #262624; color: #e8e6dc; font-size: 15px; outline: none; margin-top: 10px; }}
  input:focus {{ border-color: #d97757; }}
  button {{ width: 100%; margin-top: 16px; padding: 11px; border: 0; border-radius: 10px; background: #d97757;
            color: #fff; font-size: 15px; font-weight: 600; cursor: pointer; }}
  button:hover {{ background: #c6613f; }}
  .err {{ color: #f0a08a; font-size: 13px; margin: 12px 0 0; min-height: 1em; }}
</style></head>
<body>
<form method="post" action="{action}">
  <img src="/claude-icon.png" alt="" onerror="this.style.display='none'">
  <h1>{heading}</h1>
  <p>{intro}</p>
  {fields}
  <button type="submit">{button}</button>
  <div class="err">{error}</div>
</form>
</body></html>
"""

LOGIN = dict(
    title="Sign in", action="/login", heading="Claude", intro="Enter your password to open Claude",
    button="Sign in",
    fields='<input type="password" name="password" placeholder="Password" '
           'autocomplete="current-password" autofocus required>',
)
SETUP = dict(
    title="Welcome", action="/setup", heading="Welcome to Claude",
    intro=f"Create a password for this page. You'll use it to open Claude from any browser "
          f"(at least {MIN_LENGTH} characters).",
    button="Create password",
    fields='<input type="password" name="password" placeholder="New password" '
           f'autocomplete="new-password" minlength="{MIN_LENGTH}" autofocus required>'
           '<input type="password" name="confirm" placeholder="Confirm password" '
           f'autocomplete="new-password" minlength="{MIN_LENGTH}" required>',
)


class Handler(BaseHTTPRequestHandler):
    server_version = "claude-web-auth"

    def log_message(self, fmt, *args):  # keep the journal quiet
        pass

    def client_ip(self) -> str:
        return self.headers.get("X-Real-IP", self.client_address[0])

    def session_token(self):
        for part in self.headers.get("Cookie", "").split(";"):
            name, _, value = part.strip().partition("=")
            if name == COOKIE:
                return value
        return None

    def valid(self) -> bool:
        if not password_is_set():
            return False
        token = self.session_token()
        if not token:
            return False
        with LOCK:
            expiry = SESSIONS.get(token)
            return bool(expiry and expiry > time.time())

    def send(self, code, body=b"", ctype="text/plain", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def page(self, kind, error="", code=200):
        body = PAGE.format(error=html.escape(error), **kind).encode()
        self.send(code, body, "text/html; charset=utf-8")

    def start_session(self):
        token = secrets.token_urlsafe(32)
        with LOCK:
            SESSIONS[token] = time.time() + SESSION_DAYS * 86400
            write_atomic(SESSIONS_FILE, json.dumps(SESSIONS))
        cookie = f"{COOKIE}={token}; Path=/; Max-Age={SESSION_DAYS * 86400}; Secure; HttpOnly; SameSite=Lax"
        self.send(302, headers={"Location": "/", "Set-Cookie": cookie})

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/_auth":
            self.send(200 if self.valid() else 401)
        elif path == "/login":
            if not password_is_set():
                self.send(302, headers={"Location": "/setup"})
            elif self.valid():
                self.send(302, headers={"Location": "/"})
            else:
                self.page(LOGIN)
        elif path == "/setup":
            if password_is_set():
                self.send(302, headers={"Location": "/login"})
            else:
                self.page(SETUP)
        elif path == "/logout":
            token = self.session_token()
            with LOCK:
                if token and SESSIONS.pop(token, None):
                    write_atomic(SESSIONS_FILE, json.dumps(SESSIONS))
            self.send(302, headers={"Location": "/login",
                                    "Set-Cookie": f"{COOKIE}=; Path=/; Max-Age=0; Secure; HttpOnly; SameSite=Lax"})
        else:
            self.send(404)

    do_HEAD = do_GET

    def read_form(self):
        length = min(int(self.headers.get("Content-Length", "0") or 0), 4096)
        return parse_qs(self.rfile.read(length).decode(errors="replace"))

    def do_POST(self):
        path = self.path.split("?")[0]
        if path == "/setup":
            self.create_password()
        elif path == "/login":
            self.check_login()
        else:
            self.send(404)

    def create_password(self):
        form = self.read_form()
        password = form.get("password", [""])[0]
        confirm = form.get("confirm", [""])[0]
        with LOCK:
            if password_is_set():  # only ever allowed once
                self.send(302, headers={"Location": "/login"})
                return
            if len(password) < MIN_LENGTH:
                self.page(SETUP, f"Use at least {MIN_LENGTH} characters.", 400)
                return
            if password != confirm:
                self.page(SETUP, "The passwords don't match.", 400)
                return
            write_atomic(HASH_FILE, make_hash(password) + "\n")
        self.start_session()

    def check_login(self):
        if not password_is_set():
            self.send(302, headers={"Location": "/setup"})
            return
        ip = self.client_ip()
        now = time.time()
        with LOCK:
            count, first = FAILS.get(ip, [0, now])
            if now - first > 900:
                count, first = 0, now
        if count >= 10:
            self.page(LOGIN, "Too many attempts. Try again in 15 minutes.", 429)
            return
        password = self.read_form().get("password", [""])[0]
        if password and check_password(password):
            with LOCK:
                FAILS.pop(ip, None)
            self.start_session()
            return
        with LOCK:
            FAILS[ip] = [count + 1, first]
        time.sleep(1)
        self.page(LOGIN, "Wrong password.", 401)


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "serve"
    if cmd == "reset":
        for path in (HASH_FILE, SESSIONS_FILE):
            try:
                os.remove(path)
            except FileNotFoundError:
                pass
        print("Password removed. The next visit to the web page asks for a new one.")
        return
    SESSIONS.update(load_sessions())
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()


if __name__ == "__main__":
    main()
AUTHPY
chmod 0755 /usr/local/lib/claude-vm/claude-web-auth
id claude-web >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin claude-web
# Leftovers from the older browser-popup login.
rm -f "$CONF_DIR/htpasswd" "$CONF_DIR/ws-token" "$CONF_DIR/web-password"

cat > /etc/systemd/system/claude-web-auth.service <<'EOF'
[Unit]
Description=Claude Desktop - web login page
After=network.target

[Service]
User=claude-web
StateDirectory=claude-web-auth
StateDirectoryMode=0700
ExecStart=/usr/bin/python3 /usr/local/lib/claude-vm/claude-web-auth serve
Restart=always
RestartSec=2
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF


NOVNC_ROOT=/usr/share/novnc
WEB_DIR=/usr/local/share/claude-web
install -d -m 0755 "$WEB_DIR"
# Minimal full-window web client: just the Claude window, nothing else.
cat > "$WEB_DIR/index.html" <<'PAGE'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Claude</title>
<link rel="icon" href="/claude-icon.png">
<style>
  html, body { margin: 0; height: 100%; background: #262624; overflow: hidden; }
  #screen { width: 100%; height: 100%; }
  /* Covers Claude's own minimise / maximise / close buttons (top right). */
  #cover { position: fixed; top: 0; right: 0; width: 124px; height: 42px; z-index: 10; display: none; }
  #status { position: fixed; inset: 0; display: flex; align-items: center; justify-content: center;
            color: #c2c0b6; font: 15px system-ui, sans-serif; pointer-events: none; }
</style>
</head>
<body>
<div id="screen"></div>
<canvas id="cover" width="124" height="42"></canvas>
<div id="status">Connecting to Claude…</div>
<script type="module">
import RFB from './core/rfb.js';
const status = document.getElementById('status');
let rfb;
function connect() {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  rfb = new RFB(document.getElementById('screen'), `${proto}://${location.host}/websockify`);
  rfb.resizeSession = true;   // the Claude window follows the size of this tab
  rfb.scaleViewport = false;
  rfb.focusOnClick = true;
  rfb.addEventListener('connect', () => {
    status.style.display = 'none';
    document.getElementById('cover').style.display = 'block';
    rfb.focus();
  });
  rfb.addEventListener('disconnect', async () => {
    status.textContent = 'Reconnecting…';
    status.style.display = 'flex';
    try {
      const r = await fetch('/', { redirect: 'manual', cache: 'no-store' });
      if (r.type === 'opaqueredirect') { location.href = '/login'; return; }
    } catch (_) {}
    setTimeout(connect, 2000);
  });
  // Copy in Claude -> your computer's clipboard
  rfb.addEventListener('clipboard', (e) => { navigator.clipboard?.writeText(e.detail.text).catch(() => {}); });
}
// Your computer's clipboard -> Claude when the tab gets focus. Needs the
// browser's clipboard permission; keeps Shift+Insert and menu pastes current.
async function pushClipboard() {
  try { const t = await navigator.clipboard.readText(); if (t && rfb) rfb.clipboardPasteFrom(t); } catch (_) {}
}
window.addEventListener('focus', pushClipboard);
// Ctrl/Cmd+V: keep the keystroke from noVNC so the browser raises its own paste
// event, which carries the text without any permission. Hand the text over
// first and press Ctrl+V in Claude after it, or Claude pastes before it arrives.
let ctrlHeld = false, shiftHeld = false;
for (const type of ['keydown', 'keyup']) {
  window.addEventListener(type, (e) => {
    ctrlHeld = e.ctrlKey;
    shiftHeld = e.shiftKey;
    if (type === 'keydown' && (e.ctrlKey || e.metaKey) && !e.altKey && e.key.toLowerCase() === 'v') {
      e.stopImmediatePropagation();
    }
  }, true);
}
window.addEventListener('blur', () => { ctrlHeld = shiftHeld = false; });
document.addEventListener('paste', (e) => {
  e.preventDefault();
  if (!rfb) return;
  const text = e.clipboardData?.getData('text/plain');
  if (text) rfb.clipboardPasteFrom(text);
  const shift = shiftHeld;    // Ctrl+Shift+V stays Ctrl+Shift+V
  setTimeout(() => {
    rfb.sendKey(0xffeb, 'MetaLeft', false);
    rfb.sendKey(0xffe3, 'ControlLeft', true);
    if (shift) rfb.sendKey(0xffe1, 'ShiftLeft', true);
    rfb.sendKey(shift ? 0x56 : 0x76, 'KeyV');
    if (shift && !shiftHeld) rfb.sendKey(0xffe1, 'ShiftLeft', false);
    if (!ctrlHeld) rfb.sendKey(0xffe3, 'ControlLeft', false);
  }, 200);
});
// Hide Claude's minimise / maximise / close buttons. Each row of the cover
// copies the pixel just left of the buttons, so the title bar (and any line
// under it) carries on to the edge as if the buttons were never there.
const cover = document.getElementById('cover');
const coverCtx = cover.getContext('2d');
cover.addEventListener('mousedown', (e) => e.stopPropagation(), true);
function paintCover() {
  const canvas = document.querySelector('#screen canvas');
  if (!canvas || !canvas.width || canvas.width < 400) return;
  try {
    const src = canvas.getContext('2d', { willReadFrequently: true });
    const col = src.getImageData(canvas.width - cover.width - 4, 0, 1, cover.height).data;
    for (let y = 0; y < cover.height; y++) {
      coverCtx.fillStyle = `rgb(${col[y * 4]}, ${col[y * 4 + 1]}, ${col[y * 4 + 2]})`;
      coverCtx.fillRect(0, y, cover.width, 1);
    }
  } catch (_) {}
}
setInterval(paintCover, 300);
connect();
</script>
</body>
</html>
PAGE
cat > /etc/nginx/sites-available/claude-vm <<EOF
# Managed by claude-vm-setup. Browser access to Claude.
server {
    listen ${WEB_PORT} ssl default_server;
    listen [::]:${WEB_PORT} ssl default_server;
    server_name _;

    # Someone typed http:// on this port: send them to https://
    error_page 497 =301 https://\$host:${WEB_PORT}\$request_uri;

    ssl_certificate     ${CONF_DIR}/tls.crt;
    ssl_certificate_key ${CONF_DIR}/tls.key;
    ssl_protocols       TLSv1.2 TLSv1.3;

    root ${NOVNC_ROOT};

    # Every request below needs a signed-in session; otherwise go to /login.
    error_page 401 = @login;
    location @login {
        return 302 /login;
    }

    location = /_auth {
        internal;
        proxy_pass http://127.0.0.1:6081/_auth;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header Cookie \$http_cookie;
    }

    location ~ ^/(login|logout|setup)\$ {
        proxy_pass http://127.0.0.1:6081;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header Host \$host;
    }

    location = /claude-icon.png {
        root ${WEB_DIR};
    }

    location = / {
        auth_request /_auth;
        add_header Cache-Control "no-store" always;
        root ${WEB_DIR};
        try_files /index.html =404;
    }

    location / {
        auth_request /_auth;
        try_files \$uri \$uri/ =404;
    }

    location /websockify {
        auth_request /_auth;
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

log "Installing Claude Desktop ${EXTRA_PKGS[*]:+and dev tools}"
"${APT[@]}" update
if [[ "$IN_CONTAINER" == "yes" ]]; then
  # Cowork can't run in a container, so skip its QEMU packages.
  "${APT[@]}" install --no-install-recommends claude-desktop "${EXTRA_PKGS[@]}"
else
  "${APT[@]}" install claude-desktop "${EXTRA_PKGS[@]}"
fi
[[ "$MODE" == "update" ]] && "${APT[@]}" full-upgrade && "${APT[@]}" autoremove

# Browser tab icon
ICON="$(find /usr/share/icons/hicolor /usr/share/pixmaps -name 'claude*.png' 2>/dev/null | sort -V | tail -1 || true)"
[[ -n "$ICON" ]] && cp "$ICON" "$WEB_DIR/claude-icon.png"

# Cowork runs its tasks in a nested QEMU/KVM VM: needs /dev/kvm + vhost_vsock.
if [[ "$IN_CONTAINER" == "no" ]]; then
  log "Preparing Cowork (KVM / vhost_vsock)"
  usermod -aG kvm "$DESKTOP_USER" || true
  echo vhost_vsock > /etc/modules-load.d/vhost_vsock.conf
  modprobe vhost_vsock 2>/dev/null || log "vhost_vsock could not be loaded now (will retry on next boot)"
  if [[ ! -e /dev/kvm ]]; then
    log "WARNING: /dev/kvm is missing. Cowork needs CPU type 'host' and nested virtualization on the Proxmox host."
  fi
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
elif [[ "$MOUNT_TYPE" == "bind" ]]; then
  # Folder shared from the Proxmox host (container mount point at /mnt/projects).
  if [[ ! -L "$DESKTOP_HOME/Projects" ]]; then
    [[ -d "$DESKTOP_HOME/Projects" ]] && rmdir "$DESKTOP_HOME/Projects" 2>/dev/null || true
    [[ -e "$DESKTOP_HOME/Projects" ]] || ln -s "$MOUNT_POINT" "$DESKTOP_HOME/Projects"
  fi
  sudo -u "$DESKTOP_USER" test -w "$MOUNT_POINT" ||
    log "WARNING: ${MOUNT_POINT} is not writable by ${DESKTOP_USER}. See 'Shared folder' in the README."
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
  timeout 30 tailscale serve --bg --https=8443 https+insecure://127.0.0.1:${WEB_PORT} >/dev/null 2>&1 ||
    log "Tailscale HTTPS not set up (enable MagicDNS + HTTPS in the Tailscale admin console, then re-run: claude-vm-setup --update)"
  TAILSCALE="yes"
  save_settings
fi

# ------------------------------------------------------------------------------
# Helper commands + nightly updates
# ------------------------------------------------------------------------------
install -m 0755 "$(readlink -f "$0")" /usr/local/sbin/claude-vm-setup 2>/dev/null || true

cat > /usr/local/sbin/claude-vm-passwd <<'EOF'
#!/usr/bin/env bash
# Forget the login-page password. The next visit to the page asks for a new one.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }
systemctl stop claude-web-auth
STATE_DIRECTORY=/var/lib/claude-web-auth python3 /usr/local/lib/claude-vm/claude-web-auth reset
systemctl start claude-web-auth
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
# Short name, as in other Proxmox helper scripts.
ln -sf claude-vm-update /usr/local/sbin/update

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

  Claude Desktop
  --------------
  Open        : https://<this-ip>:${WEB_PORT}/
  Update now  : update                      (nightly: ${AUTO_UPDATE})
  Password    : claude-vm-passwd  (forget it; set a new one in the browser)
  Settings    : /etc/claude-vm/settings.env, then claude-vm-setup --update
  Restart     : sudo systemctl restart claude-vm-desktop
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
systemctl enable claude-vm-desktop.service claude-vm-websockify.service claude-web-auth.service nginx
systemctl restart claude-vm-desktop.service
systemctl restart claude-vm-websockify.service claude-web-auth.service
systemctl restart nginx

rm -f "$SECRETS_FILE" "$LEGACY_SECRET_FILE"
touch "$DONE_MARK"
echo "READY" > "$STATUS_FILE"
systemctl disable claude-vm-setup.service >/dev/null 2>&1 || true
log "Setup complete (${MODE}). Open https://<ip>:${WEB_PORT}/ in your browser."
