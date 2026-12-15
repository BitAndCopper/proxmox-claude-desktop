<p align="center"><img src="assets/logo.svg" width="160" alt="Claude Desktop VM for Proxmox logo"></p>

# Claude Desktop VM for Proxmox VE

A Proxmox helper script that creates a Debian 13 virtual machine running the
official **Claude Desktop** app (Linux beta) on an always-on desktop you open
**in your browser**. Your own computer can be off; Claude keeps running on the
server, and you open a browser tab whenever you need to approve a prompt or
check on a task.

## Install

Run this in the **Proxmox VE host shell** (as root):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main/claude-desktop-vm.sh)"
```

Choose **Create a new Claude Desktop VM**, then **Default** or **Advanced**.

| Setting | Default | Advanced lets you |
| --- | --- | --- |
| VM | next free ID, `claude-desktop`, 4 cores (type `host`), 8 GiB RAM, 40 GB disk | change all of these, VLAN, static IP |
| Proxmox tags | `claude;ai` | set your own |
| Nightly updates | on | turn off |
| Claude Code CLI + dev tools | on (git, Node.js, Python, build tools, ripgrep, jq, tmux) | turn off |
| Tailscale | off | paste an auth key to join your tailnet |
| Projects folder | `~/Projects` on the VM disk | mount an SMB or NFS share from your NAS there |

The script downloads the official Debian 13 cloud image, builds the VM, and on
first boot installs XFCE, a TigerVNC display, noVNC + nginx, Firefox,
[Claude Desktop](https://code.claude.com/docs/en/desktop-linux) and
[Claude Code](https://code.claude.com/docs/en/setup) from Anthropic's apt
repositories (signing key fingerprints are checked). It waits until everything
is ready (about 5 to 15 minutes) and prints the web address and a generated
password.

## Use it

Open `https://<vm-ip>/` in any browser, accept the self-signed certificate
warning once, and log in as user `claude` with the password the script
printed. You land straight on the desktop with Claude open. Sign in to Claude
once (Firefox inside the VM opens for the sign-in). The sign-in is kept in the
VM's keyring.

- The desktop keeps running when you close the tab, and starts by itself
  after a reboot, with Claude launched automatically.
- The screen size follows your browser window.
- Copy and paste between your computer and the VM goes through the noVNC
  clipboard panel (the arrow on the left edge).

## Update

- **Automatic:** every night around 4 AM (VM time) Debian, Claude Desktop and
  Claude Code are updated. A running Claude keeps its version until you quit
  and reopen it. Log: `/var/log/claude-vm-update.log`.
- **From Proxmox:** run the install command again and choose **Update or
  repair an existing one**. It pushes the latest setup script into the VM,
  re-applies the configuration, upgrades everything and leaves your open
  desktop running. You can also add Tailscale this way.
- **Inside the VM:** `sudo claude-vm-update`.

## Tailscale

Create an auth key at login.tailscale.com > Settings > Keys and paste it in
Advanced settings (or when updating). The VM joins your tailnet under its
hostname, so you can open `https://<tailscale-ip>/` from your phone or laptop
anywhere, without opening ports on your router.

If **MagicDNS** and **HTTPS certificates** are on in your Tailscale admin
console, the VM also serves a real certificate at
`https://<hostname>.<your-tailnet>.ts.net:8443/` (no browser warning).

## NAS projects folder

Pick SMB or NFS in Advanced settings and the share is mounted at
`/mnt/projects`, linked as `~/Projects`, so Claude works on files that live on
your NAS and survive a rebuild of the VM.

- SMB: `//192.168.1.10/projects` plus a username and password (stored in
  `/etc/claude-vm/smb-credentials`, root only).
- NFS: `192.168.1.10:/mnt/tank/projects`. Make sure the export allows the VM's
  IP and that files are writable by uid 1000 (the `claude` user).

To change it later, edit `/etc/claude-vm/settings.env` in the VM and run
`sudo claude-vm-setup --update`.

## Real certificate with your reverse proxy

If you already run a reverse proxy with a domain, point it at the VM to get a
proper certificate. The VM keeps its own password, so the proxy only needs to
forward traffic and allow websockets.

**Nginx Proxy Manager:** add a Proxy Host for e.g. `claude.example.com`,
scheme `https`, forward host = VM IP, port `443`, turn on **Websockets
Support**, and request a Let's Encrypt certificate on the SSL tab.

**Caddy:**

```caddy
claude.example.com {
    reverse_proxy https://<vm-ip> {
        transport http {
            tls_insecure_skip_verify
        }
    }
}
```

**Traefik:** a router for your host with a service pointing at
`https://<vm-ip>:443` and a `serversTransport` with `insecureSkipVerify: true`.

Keep it on your LAN or VPN unless you add extra protection (see below).

## Cowork

Cowork runs its tasks in a nested QEMU/KVM VM. The VM is created with CPU type
`host`, and the setup adds the user to the `kvm` group and loads `vhost_vsock`.
Your Proxmox host must have nested virtualization on:

```bash
cat /sys/module/kvm_intel/parameters/nested   # or kvm_amd; should print Y or 1
```

If it doesn't, enable it (`options kvm_intel nested=1` or `options kvm_amd nested=1`
in `/etc/modprobe.d/kvm.conf`), reboot the host, then restart the VM. Give the
VM 16 GiB RAM if you use Cowork a lot.

## Inside the VM

| Command / file | What it does |
| --- | --- |
| `sudo claude-vm-update` | Update Debian, Claude Desktop and Claude Code now |
| `sudo claude-vm-passwd` | Change the web/desktop password |
| `sudo claude-vm-setup --update` | Re-apply settings from `/etc/claude-vm/settings.env` |
| `sudo systemctl restart claude-vm-desktop` | Restart the desktop session |
| `claude` | Claude Code CLI in the terminal (if dev tools are on) |
| `/var/log/claude-vm-setup.log` | Setup log |

From the Proxmox host you can run these without logging in, e.g.
`qm guest exec <vmid> -- claude-vm-update`.

## Security notes

- Access is HTTPS with a password (nginx basic auth). The VNC server itself only
  listens on `localhost` inside the VM.
- **Don't port-forward it to the internet.** Use Tailscale (above), WireGuard,
  or an identity-aware proxy (Cloudflare Access, Authentik) for outside access.
  Anyone with the password controls your Claude.
- The desktop keyring has an empty password so it can unlock without a console
  login; the web password is what protects the VM. Your Claude sign-in token
  is on the VM disk, so treat VM backups as sensitive.
- Claude Code runs commands inside this VM, which keeps mistakes away from your
  other machines. Only mount NAS shares Claude should be able to change.

## Limitations

- Claude Desktop on Linux is a beta. Computer Use is not available on Linux.
- amd64 Proxmox hosts only.

## Files

- `claude-desktop-vm.sh` runs on the Proxmox host: creates or updates the VM.
- `guest/claude-vm-setup.sh` runs inside the VM on first boot and on updates.
- `assets/logo.svg` / `logo.png` is the project logo (regenerate with `python3 assets/make-logo.py`).

## License

MIT
