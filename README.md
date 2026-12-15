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

Pick **Default** or **Advanced** settings (Advanced lets you change the ID, resources, network, screen size and Proxmox tags; the default tags are `claude` and `ai`). The script:

1. downloads the official Debian 13 cloud image,
2. creates a VM (q35, UEFI, CPU type `host`, 4 cores, 8 GiB RAM, 40 GB disk by default),
3. on first boot installs XFCE, a TigerVNC display, noVNC + nginx, Firefox and
   Claude Desktop from [Anthropic's apt repository](https://code.claude.com/docs/en/desktop-linux)
   (the signing key fingerprint is checked),
4. prints the web address and a generated password.

First boot takes about 5 to 15 minutes. The script waits and tells you when
it's ready.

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

## Inside the VM

| Command | What it does |
| --- | --- |
| `sudo claude-vm-update` | Update Debian and Claude Desktop (Claude does not update itself on Linux) |
| `sudo claude-vm-passwd` | Change the web/desktop password |
| `sudo systemctl restart claude-vm-desktop` | Restart the desktop session |
| `/var/log/claude-vm-setup.log` | First-boot install log |

From the Proxmox host you can run these without logging in, e.g.
`qm guest exec <vmid> -- claude-vm-update`.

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

## Security notes

- Access is HTTPS with a password (nginx basic auth). The VNC server itself only
  listens on `localhost` inside the VM.
- The certificate is self-signed. Put the VM behind your own reverse proxy
  (with a real certificate) if you want, but **don't expose it to the internet
  without extra protection** such as a VPN (Tailscale, WireGuard) or an
  identity-aware proxy. Anyone with the password controls your Claude.
- The desktop keyring has an empty password so it can unlock without a console
  login; the web password is what protects the VM.

## Limitations

- Claude Desktop on Linux is a beta. Computer Use is not available on Linux.
- amd64 Proxmox hosts only.

## Files

- `claude-desktop-vm.sh` runs on the Proxmox host and builds the VM.
- `guest/claude-vm-setup.sh` runs once inside the VM on first boot.

## License

MIT
