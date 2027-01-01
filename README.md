# frame-tailscale

Install Tailscale on a Steam Frame (SteamOS, immutable root) from upstream's
pinned ARM64 tarball. General traffic goes through a Mullvad exit node, while
Valve AS32590 traffic bypasses it via `ip rule pref 2500 lookup main` rules
generated from Valve's live lists. To update Tailscale, bump the pinned
version and SHA256.

Run the script on the Frame itself with `sudo`, or connect to the Frame over
SSH at **`frame.local`** (mDNS, no fixed IP needed). The default user is
`steamos`; override it with `FRAME_USER`.

## Quick start

```sh
git clone https://github.com/WolfdeerStudios/steam-frame-tailscale.git
scp steam-frame-tailscale/frame-tailscale.sh steamos@frame.local:~/frame-tailscale.sh
ssh -t steamos@frame.local 'sudo bash ~/frame-tailscale.sh install --dry-run'
ssh -t steamos@frame.local 'sudo bash ~/frame-tailscale.sh install'
```

On an interactive shell, `install` sets the Tailscale operator, starts login if
needed, prints the URL to open, then lists exit nodes and asks for one (leave
blank to skip). On a non-interactive shell it prints the `tailscale set` and
`tailscale up` commands instead. Existing settings, including an exit node, are
preserved.

To set or change an exit node without the prompt:

```sh
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale exit-node list'
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale set --exit-node=<mullvad-name-or-ip> --exit-node-allow-lan-access=true'
ssh steamos@frame.local 'bash ~/frame-tailscale.sh verify'
```

`install --exit-node=<name-or-ip>` also works.

See [RUNBOOK.md](RUNBOOK.md) for the full sequence and pass criteria.

## Commands

| Mode | Effect |
|---|---|
| `install` | Install/update Tailscale, sign in, pick an exit node, install AS32590 rules |
| `update` | Re-fetch the pinned version and restart the daemon; preserves existing exit node and settings |
| `valve-rules` | Regenerate + apply AS32590 rules only (idempotent) |
| `verify` | Read-only; 8 checks on the Frame (services, active `valve-routes`, rules, Valve routing, LAN) - exits non-zero on failure |
| `check-update` | Read-only; prints the new pin if upstream stable is newer (no root) |

`./frame-tailscale.sh --help` prints modes, options, environment variables, and
examples.

Exit-node selection always sets `--exit-node-allow-lan-access=true`:
without it the exit node hijacks the default route and LAN/mDNS access
(`frame.local`) goes dark.

Every mutating mode accepts `--dry-run` (prints the plan, touches nothing).
`--exit-node=NAME|IP` selects a Mullvad exit node. Without it, an interactive
shell asks for one (leave blank to skip on a fresh install or keep the current
node on `update`) and a non-interactive shell prints the command; the script
never guesses an exit node.

## How it works

- Binaries live in `/home/<FRAME_USER>/tailscale`, since `/opt` is read-only.
  The daemon runs under systemd with an nftables firewall-mode override
  (legacy iptables fails to initialize on the Frame), plus an
  `atomic-update.conf.d` entry so SteamOS upgrades keep the PATH and defaults
  files.
- Version and SHA256 are **pinned**; the tarball is verified against the pin
  *and* upstream's live `.sha256` before install. Update by bumping
  `TS_VERSION`/`TS_SHA256_ARM64` together.
- AS32590 rules are generated from `https://as32590.net/ipv4.txt` and
  `https://as32590.net/ipv6.txt` (IPv4 + IPv6) into
  `/etc/systemd/system/valve-routes.{sh,service}`. Regeneration clears existing
  pref 2500 rules first, so the service can be restarted safely. The service is
  enabled and restarted on install, applied immediately, and re-applied at boot.

## Requirements

- Steam Frame, `sudo`, and `curl`, `jq`, `tar`, `sha256sum`, `systemd`.
- A Tailscale account; a purchased Mullvad add-on and device access for
  exit-node use (admin console or tailnet policy `nodeAttrs`).
- Tested on SteamOS holo 0.5.11 (`aarch64`), Tailscale 1.106.6: install,
  update, verify, and reboot persistence pass. SteamOS-upgrade survival is
  **not yet verified**.

## Files

- `frame-tailscale.sh` - the installer
- `RUNBOOK.md` - install sequence and verification

## Credits

Layout follows [sherbondy/frame-tailscale](https://github.com/sherbondy/frame-tailscale)
(home-dir binaries, nftables override, atomic-update config), itself adapted
from [deck-tailscale](https://github.com/tailscale-dev/deck-tailscale).
That repo has no LICENSE, so this script is a reimplementation with
attribution, and adds pinning/checksums, exit-node selection, and the AS32590
bypass.

## License

MIT - see [LICENSE](LICENSE).
