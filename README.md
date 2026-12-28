<p align="center"><img src="assets/logo.svg" width="160" alt="Claude Desktop for Proxmox logo"></p>

# Claude Desktop for Proxmox VE

Run the official **Claude Desktop** app (Linux beta) as a service on your
Proxmox server, like Pi-hole or Homarr. Open its address in any browser and
**the whole tab is Claude**: no desktop, no taskbar, nothing else. Your own
computer can be off; Claude keeps running on the server, and you open the tab
whenever you need to approve a prompt or check on a task.

## Install (container, recommended)

Run this in the **Proxmox VE host shell** (as root):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main/claude-desktop.sh)"
```

Choose **Create a new Claude container**, then **Default** or **Advanced**.

| Setting | Default | Advanced lets you |
| --- | --- | --- |
| Container | next free ID, hostname `claude`, 2 cores, 4 GiB RAM, 12 GB disk, unprivileged | change all of these, VLAN, static IP |
| Proxmox tags | `claude;ai` | set your own |
| Web port | `8484` | pick another |
| Nightly updates | on | turn off |
| Claude Code CLI + dev tools | off | turn on (git, Node.js, Python, build tools) |
| Tailscale | off | paste an auth key to join your tailnet |
| Shared folder | none | show a folder from the Proxmox host as `~/Projects` |

It downloads the Debian 13 container template, creates the container, installs
[Claude Desktop](https://code.claude.com/docs/en/desktop-linux) from Anthropic's
apt repository (the signing key fingerprint is checked), and prints the address.
Takes about 3 to 8 minutes. Nothing to type in the command line: you set your
password in the browser.

### Need Cowork? Use the VM version

Cowork runs its tasks in a virtual machine of its own, which a container can't
do. If you want Cowork, use the VM script instead. It shows exactly the same
Claude-only browser tab:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/BitAndCopper/proxmox-claude-desktop/main/claude-desktop-vm.sh)"
```

The VM needs more resources (8 GiB RAM or more is recommended) and nested
virtualization on the host (see [Cowork](#cowork)).

## Use it

Open `https://<ip>:8484/` in any browser and accept the self-signed certificate
warning once.

- **First visit:** a welcome page asks you to create your password (like
  Pi-hole or Homarr's first-run setup). Do this right after installing, since
  whoever opens the page first sets it.
- **After that:** a login page asks for the password, then the tab shows
  Claude, filling the whole window. You stay logged in for 30 days per browser.
- **Forgot the password?** Run the install command again and pick **Reset the
  web login password**, or run `pct exec <ctid> -- claude-vm-passwd` on the
  Proxmox host. The next visit asks you to create a new one.

- **First Claude sign-in:** Claude opens a browser window for the sign-in. When it's
  done and you're back in Claude, close that browser with **Ctrl+Q**. The
  sign-in is kept, so you only do this once.
- Claude keeps running when you close the tab, and starts by itself after a
  reboot. If it ever quits, it starts again automatically.
- The Claude window follows the size of your browser tab.
- Text copy and paste work between your computer and Claude with **Ctrl+C** and
  **Ctrl+V** (allow clipboard access if the browser asks). Images can't be
  pasted this way.

## What runs in the container

Only what's needed to show Claude in a browser, with nothing else on screen:

- Claude Desktop itself
- a virtual screen (TigerVNC, only reachable from inside the container) with a
  tiny window manager that keeps Claude full-screen
- nginx + a small web page that shows that screen in your browser, and a tiny
  login service for the password page (HTTPS)

Firefox is installed only for the one-time sign-in and isn't running otherwise.

## Update

- **Automatic:** every night around 4 AM, Debian and Claude Desktop are
  updated. A running Claude keeps its version until it restarts. Log:
  `/var/log/claude-vm-update.log`.
- **From Proxmox:** run the install command again and choose **Update or
  repair an existing one**. You can also add Tailscale this way.
- **Inside the container:** type `update` (short for `claude-vm-update`).

## Tailscale

Create an auth key at login.tailscale.com > Settings > Keys and paste it in
Advanced settings (or when updating). Claude joins your tailnet under its
hostname, so you can open `https://<tailscale-ip>:8484/` from your phone or laptop
anywhere, without opening ports on your router. The script gives the container
access to `/dev/net/tun` for this.

If **MagicDNS** and **HTTPS certificates** are on in your Tailscale admin
console, it also serves a real certificate at
`https://<hostname>.<your-tailnet>.ts.net:8443/` (no browser warning).

## TPM (security chip)

Claude Desktop uses a TPM to link the computer it runs on to your threads. If
the Proxmox host has one (`/dev/tpmrm0`), new containers get access to it by
default. Advanced settings can turn that off, and **Update or repair an
existing one** offers to add it to older containers.

- No `/dev/tpmrm0` on the host? Turn on the TPM in the BIOS (Intel PTT or AMD
  fTPM), reboot, then run the update.
- Say no if the host uses its TPM to unlock encrypted disks, because the
  container talks to the same chip.
- The container may not start on a host without a TPM, for example after
  restoring a backup elsewhere. Remove the line with
  `pct set <id> --delete dev0` (check the number with `pct config <id>`).

This applies to the container version only.

## Shared folder

In Advanced settings you can give a folder on the Proxmox host (for example a
NAS share already mounted at `/mnt/pve/nas/projects`). It appears in Claude as
`~/Projects`. Because the container is unprivileged, its user shows up on the
host as uid `101000`, so make the folder writable for it:

```bash
chown -R 101000:101000 /mnt/pve/nas/projects
```

(The VM version can mount SMB or NFS shares directly instead.)

## Real certificate with your reverse proxy

If you already run a reverse proxy with a domain, point it at Claude to get a
proper certificate. Claude keeps its own password, so the proxy only needs to
forward traffic and allow websockets.

**Nginx Proxy Manager:** add a Proxy Host for e.g. `claude.example.com`,
scheme `https`, forward host = Claude's IP, port `8484`, turn on **Websockets
Support**, and request a Let's Encrypt certificate on the SSL tab.

**Caddy:**

```caddy
claude.example.com {
    reverse_proxy https://<claude-ip>:8484 {
        transport http {
            tls_insecure_skip_verify
        }
    }
}
```

**Traefik:** a router for your host with a service pointing at
`https://<claude-ip>:8484` and a `serversTransport` with `insecureSkipVerify: true`.

## Cowork

VM version only. The VM is created with CPU type `host`, and the setup adds the
user to the `kvm` group and loads `vhost_vsock`. Your Proxmox host must have
nested virtualization on:

```bash
cat /sys/module/kvm_intel/parameters/nested   # or kvm_amd; should print Y or 1
```

If it doesn't, enable it (`options kvm_intel nested=1` or `options kvm_amd nested=1`
in `/etc/modprobe.d/kvm.conf`), reboot the host, then restart the VM.

## Commands

Run inside the container (`pct enter <id>`) or VM:

| Command / file | What it does |
| --- | --- |
| `update` (or `claude-vm-update`) | Update Debian and Claude Desktop now |
| `claude-vm-passwd` | Forget the web password; the next visit asks for a new one |
| `claude-vm-setup --update` | Re-apply settings from `/etc/claude-vm/settings.env` |
| `systemctl restart claude-vm-desktop` | Restart Claude |
| `/var/log/claude-vm-setup.log` | Setup log |

From the Proxmox host: `pct exec <id> -- claude-vm-update` (container) or
`qm guest exec <id> -- claude-vm-update` (VM).

## Security notes

- Access is HTTPS with a login page. The password is stored only as a salted
  hash, wrong guesses are slowed down and locked out after 10 tries, and the
  screen Claude draws on is only reachable from inside the container.
- **Don't port-forward it to the internet.** Use Tailscale (above), WireGuard,
  or an identity-aware proxy (Cloudflare Access, Authentik) for outside access.
  Anyone with the password controls your Claude.
- The keyring that keeps Claude signed in has no password of its own, so it
  never pops up asking for one; the login page is what protects access. Your Claude sign-in
  token is on the container disk, so treat backups as sensitive.

## Limitations

- Claude Desktop on Linux is a beta. Computer Use is not available on Linux.
- Cowork needs the VM version.
- amd64 Proxmox hosts only.

## Files

- `claude-desktop.sh` runs on the Proxmox host: creates or updates the container.
- `claude-desktop-vm.sh` runs on the Proxmox host: creates or updates the VM version.
- `guest/claude-vm-setup.sh` runs inside the container or VM to install and update.
- `assets/logo.svg` / `logo.png` is the project logo (regenerate with `python3 assets/make-logo.py`).

## License

MIT
