# reMarkable 2 lockdown

The tablet as a tailnet node that talks to nothing else: Wi-Fi carries
tailscaled and nothing more, the stock software's cloud traffic goes to
rmfakecloud over the tailnet, and nothing on the tablet can fetch a firmware
update. Built by the root flake (`.#remarkable2-bundle`), installed over the USB
cable by the scripts here. The tablet runs its stock firmware and xochitl; the
bundle adds a kernel and a userland beside them.

## Shape

```
tablet
├── kernel            reMarkable 5.4.70 + TUN + nf_tables, all built in (kernel-required.txt)
├── /opt/rm-lockdown  userland (rootfs: replaced by every firmware update)
│   ├── rm-lockdown-firewall.service   nftables table inet rm_lockdown, fail-closed, before network-pre
│   ├── rm-lockdown-verify.timer       every minute: table loaded and unchanged, else Wi-Fi off
│   ├── rm-lockdown-tailscaled.service tailscaled under gid 41641 — the only thing allowed on Wi-Fi
│   ├── rm-lockdown-proxy.service      127.0.0.1:443 → https://rmfakecloud.svc.idanreed.com
│   ├── /etc/hosts block               cloud names → 127.0.0.1; headscale, rmfakecloud pinned (no DNS)
│   └── /etc/modprobe.d gate           brcmfmac loads only while the table is intact
└── /home/root/.config/rm-lockdown     env, tailscale state, proxy cert (survives updates)
```

| Interface | Out | In |
|---|---|---|
| `usb0` (cable) | everything | everything — physical access is the recovery path |
| `tailscale0` | the services VM on 443 | SSH |
| `wlan0` | DHCP; tailscaled's sockets only: TLS + STUN to the VPS, WireGuard from its port | WireGuard to its port |

The match on Wi-Fi is the socket's gid (kernel 5.4 has no cgroupv2 match).
Every process on the tablet runs as root, so this stops the stock software's
cloud, telemetry and update traffic — not a root process set on impersonating
tailscaled. The home router's rule (the tablet's MAC reaches only the VPS and
the LAN) is the control that survives a reflash.

## Files

| Path | What |
|---|---|
| `default.nix`, `kernel.nix`, `userland.nix`, `rmfakecloud-proxy.nix`, `bundle.nix` | the flake's `remarkable2-kernel`, `-userland`, `-bundle` |
| `kernel-required.txt` | options that must be `=y`; the build fails otherwise, install-kernel.sh checks the booted kernel |
| `device/` | everything installed on the tablet: scripts, units, the modprobe gate, `env.example` |
| `pin` | the firmware and kernel the bundle is for; the install scripts refuse a mismatch |
| `probe.sh` | read-only report on a stock tablet; ends with the values `pin` needs |
| `install.sh` | userland on (or `--uninstall` off); never the kernel |
| `install-kernel.sh` | kexec trial, then `--persist` into `/boot`; `--restore-stock` |
| `bootstrap.sh` | the one-time credentials: SSH key, proxy certificate, tailnet key |
| `mkcerts.sh` | the proxy certificate; destroys its CA key after signing |

Sizes: the userland is ~58 MB on the rootfs (tailscaled ~36, curl ~9,
rmfakecloud-proxy ~7), the kernel and modules ~11 MB. Both install scripts
check free space first; probe.sh's `df` says what the tablet has.

The kernel recipe and package set come from the `remarkable2` flake input
(usertam/remarkable2), which carries no licence: it is consumed, never copied.

## Install, in order

Everything runs on the desktop, the tablet on the USB cable (`root@10.11.99.1`,
stock root password in Settings > Help > About).

| Step | Command | Needs |
|---|---|---|
| 1 | `remarkable2/probe.sh > probe.txt`, then fill `pin` from its last block | — |
| 2 | rehearse recovery: boot the other A/B slot on purpose; know USB recovery; set `RECOVERY_REHEARSED=yes` | step 1 |
| 3 | `nix build .#remarkable2-bundle` | `pin`'s `KERNEL_SOURCE_REV` matches the firmware's kernel branch |
| 4 | `remarkable2/bootstrap.sh --pubkey <key.pub> ssh` (optional: no password prompts after) | — |
| 5 | `remarkable2/install.sh --allow-radio-off` — Wi-Fi goes off on the stock kernel | 3 |
| 6 | `remarkable2/install-kernel.sh` — kexec trial, checks options and firewall | 5 |
| 7 | `remarkable2/bootstrap.sh proxy`, then pair in the rmfakecloud UI | 6 |
| 8 | `remarkable2/bootstrap.sh tailnet` | 6; `tag:remarkable` in `headscale-vps/policy.hujson` |
| 9 | `remarkable2/install-kernel.sh --persist`, reboot, `uname -r` | 6, step 2 |

`install.sh` finds the VPS address by resolving `headscale.idanreed.com` on the
desktop when the tablet has no env yet; `--vps-ip` overrides it. After a power
cycle on the stock kernel (a failed trial), Wi-Fi stays off: the firewall
cannot load there, which is the point.

## Credentials

| What | One-time item | Persists on the tablet | Expires | Revoke |
|---|---|---|---|---|
| tailnet | single-use 15-minute `tag:remarkable` preauth key, VPS → pipe → tablet tmpfs | node key, `/home` | never (`node.expiry = 0`) | `headscale nodes delete` |
| rmfakecloud | the UI's pairing code, consumed on use | device token | never | the tailnet delete above: rmfakecloud is reachable only over the tailnet |
| proxy TLS | `mkcerts.sh` CA, key destroyed after signing | leaf cert + key, `/home` | 10 years | `install.sh --uninstall` |
| SSH | a public key | `authorized_keys`, `/home` | — | remove the line |

## Firmware updates

An update replaces the root filesystem: kernel, `/opt/rm-lockdown`, units,
hosts block and modprobe gate are gone, and the tablet is stock again. The
masked updater and the firewall exist to stop that happening by accident. To
update on purpose: re-run `probe.sh` on the new version, move `pin` and the
kernel source to the new branch, rebuild, and repeat steps 5, 6 and 9 —
`/home` keeps the env, the tailnet identity and the proxy certificate, so
bootstrap does not repeat.
