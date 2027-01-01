# Steam Frame install runbook

Preconditions: `aarch64`, SteamOS holo 0.5.11, no Tailscale installed, clean
`ip rule` tables, default route via the local gateway. The script needs `curl`,
`jq`, `sha256sum`, `tar`, `systemctl`, `ip`. Password `sudo` is fine; run the
script interactively.

## 1. Transfer the script

```sh
scp frame-tailscale.sh steamos@frame.local:~/frame-tailscale.sh
ssh steamos@frame.local 'bash -n ~/frame-tailscale.sh'
```

## 2. Dry-run first (no changes)

```sh
ssh steamos@frame.local 'sudo bash ~/frame-tailscale.sh install --dry-run'
```

Expect: download of `tailscale_1.106.6_arm64.tgz`, checksum plan, unit
installation, login and exit-node plan, Valve rules preview (15 rules), and a
`valve-routes.service` restart. On a fresh install, no exit node is set yet.

## 3. Install and sign in

```sh
ssh -t steamos@frame.local 'sudo bash ~/frame-tailscale.sh install'
```

On an interactive shell the script sets the operator with
`tailscale set --operator=steamos`, then runs `tailscale up` with no flags (so
existing exit-node and other settings are preserved), prints the login URL, and
waits for sign-in. On a non-interactive shell it prints the login commands
instead:

```sh
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale set --operator=steamos'
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale up'
# open the printed URL in a browser on the frame or another device
```

## 4. Pick a Mullvad exit node

After sign-in, the interactive `install` lists exit nodes and asks for one
(leave blank to skip on a fresh install, or to keep the current node on
`update`). To pick or change one later:

```sh
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale exit-node list'
```

Then (always set `--exit-node-allow-lan-access=true`; without it the exit node
hijacks the default route and `frame.local`/LAN access goes dark):

```sh
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale set --exit-node=<name-or-ip> --exit-node-allow-lan-access=true'
# or: sudo bash ~/frame-tailscale.sh install --exit-node=<name-or-ip>
```

If LAN access is ever lost after an exit-node change, restore with:

```sh
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale set --exit-node-allow-lan-access=true'
```

## 5. Verify

```sh
ssh steamos@frame.local 'bash ~/frame-tailscale.sh verify'
ssh steamos@frame.local 'sudo /home/steamos/tailscale/tailscale status; ip rule show; ip -6 rule show; ip route get 45.121.184.1; curl -s https://am.i.mullvad.net/json'
```

Pass: `verify` prints `8 ok, 0 failed` (arch, `tailscaled` active/enabled,
`valve-routes` enabled/active, all 15 pref 2500 rules, Valve traffic via the
LAN gateway, LAN/mDNS reachable); `tailscale status` shows the Mullvad exit
node; `ip route get 45.121.184.1` uses the local gateway (not `tailscale0`);
`am.i.mullvad.net` reports `"mullvad_exit_ip": true`.

After a reboot, `valve-routes.service` re-applies the pref 2500 rules at boot.
Run `verify` again and expect `8 ok, 0 failed`.

If a Valve IP still routes via `tailscale0`, the `lookup main` bypass is not
working; stop and inspect the rules instead of trying more.

## Update / rollback

Update sequence:

1. `bash ~/frame-tailscale.sh check-update` (no sudo)
2. Bump `TS_VERSION` + `TS_SHA256_ARM64` together in the script, using
   the values `check-update` prints.
3. `sudo bash ~/frame-tailscale.sh update --dry-run`
4. `sudo bash ~/frame-tailscale.sh update`
5. `bash ~/frame-tailscale.sh verify`

`update` restarts `tailscaled`, waits for it to settle (normally `Running` when
already signed in), and preserves the existing exit node and settings. If
prompted for an exit node, press Enter to keep the current one.

- Valve lists changed: `sudo bash ~/frame-tailscale.sh valve-rules` (clears
  existing pref 2500 rules and re-applies the new lists).
- Uninstall Tailscale only (preserves `/var/lib/tailscale`): `sudo systemctl
  disable --now tailscaled && sudo rm -rf /home/steamos/tailscale
  /etc/systemd/system/tailscaled.service
  /etc/systemd/system/tailscaled.service.d /etc/profile.d/tailscale.sh
  /etc/default/tailscaled /etc/atomic-update.conf.d/tailscale.conf && sudo
  systemctl daemon-reload` (adjust `/home/steamos` if `FRAME_USER` differs).
- Valve rules: `sudo systemctl disable --now valve-routes.service && sudo rm
  /etc/systemd/system/valve-routes.*`
