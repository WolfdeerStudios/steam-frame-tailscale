#!/usr/bin/env bash
# frame-tailscale.sh - install/update Tailscale on a Steam Frame (SteamOS,
# immutable root) from upstream's pinned ARM64 tarball, then route Valve
# AS32590 traffic around the exit node via `ip rule pref 2500 lookup main`.
#
# Layout follows sherbondy/frame-tailscale (home-dir binaries, nftables
# override, atomic-update config; no LICENSE in that repo, so reimplemented
# with citation). Differences: version + SHA256 pinned, checksum verified,
# Mullvad exit-node selection, AS32590 (IPv4 + IPv6) bypass rules generated
# from the live as32590.net lists; idempotent, and supports `--dry-run`.
#
# Run on the Frame itself, as root (sudo). Reach it over SSH at
# frame.local (mDNS) - no fixed IP needed; see README.md.
#
# Usage:
#   sudo ./frame-tailscale.sh install [--dry-run] [--exit-node=NAME|IP]
#   sudo ./frame-tailscale.sh update  [--dry-run] [--exit-node=NAME|IP]
#   sudo ./frame-tailscale.sh valve-rules [--dry-run]   # rules only
#   sudo ./frame-tailscale.sh verify                 # read-only checks
#   ./frame-tailscale.sh check-update                # read-only, no root
# Env overrides: FRAME_USER (default steamos), TS_VERSION, TS_SHA256,
#   TS_SHA256_ARM64, MULLVAD_EXIT_NODE, AS32590_IPV4_URL, AS32590_IPV6_URL,
#   INSTALL_DIR, VALVE_UNIT_DIR
set -eu -o pipefail

FRAME_USER="${FRAME_USER:-steamos}"
TS_VERSION="${TS_VERSION:-1.106.6}"
# Pinned SHA256 for arm64; TS_SHA256 (env) overrides for other arches.
# x86_64 is accepted for testing only: bump TS_SHA256 together with TS_VERSION.
TS_SHA256_ARM64="${TS_SHA256_ARM64:-76acc25127c51ea02241030e996e986144d8b9e1097140bba84bd37853ed0c28}"
MULLVAD_EXIT_NODE="${MULLVAD_EXIT_NODE:-}"
INSTALL_DIR="${INSTALL_DIR:-/home/${FRAME_USER}/tailscale}"
VALVE_UNIT_DIR="${VALVE_UNIT_DIR:-/etc/systemd/system}"
AS32590_IPV4_URL="${AS32590_IPV4_URL:-https://as32590.net/ipv4.txt}"
AS32590_IPV6_URL="${AS32590_IPV6_URL:-https://as32590.net/ipv6.txt}"
DRY_RUN=0
MODE=""
DLOAD_DIR=""
VALVE_TMP=""

cleanup() {
  if [[ -n "$DLOAD_DIR" ]]; then rm -rf -- "$DLOAD_DIR"; fi
  if [[ -n "$VALVE_TMP" ]]; then rm -f -- "$VALVE_TMP"; fi
}
trap cleanup EXIT

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

is_interactive() { [[ -t 0 && -t 1 ]]; }

tailscale_state() {
  local state
  state="$("${INSTALL_DIR}/tailscale" status --json 2>/dev/null | jq -r '.BackendState // "?"' 2>/dev/null || true)"
  printf '%s\n' "${state:-?}"
}

wait_tailscale_state() {
  local i state
  for ((i = 0; i < 60; i++)); do
    state="$(tailscale_state)"
    case "$state" in
      ""|"?"|NoState|Starting) sleep 0.5 ;;
      *) printf '%s\n' "$state"; return 0 ;;
    esac
  done
  tailscale_state
}

run() { # print the command, execute unless --dry-run
  if (( DRY_RUN )); then
    # Drain piped stdin (e.g. `cat <<EOF | run tee`) so the producer does
    # not die on SIGPIPE - but never wait on an interactive terminal.
    [ -t 0 ] || cat >/dev/null
    printf '+ %s\n' "$*"
  else "$@"; fi
}

require_root() { (( EUID == 0 )) || die "run as root: sudo ./frame-tailscale.sh ${MODE:-install}"; }

require_cmds() {
  local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "missing prerequisite: $c"; done
}

detect_arch() {
  case "$(uname -m)" in
    aarch64|arm64) ARCH=arm64; TS_SHA256="${TS_SHA256:-$TS_SHA256_ARM64}" ;;
    x86_64|amd64)
      ARCH=amd64
      [[ -n "${TS_SHA256:-}" ]] || die "no pinned SHA256 for amd64 - set TS_SHA256 (and TS_VERSION) to test on x86_64"
      say "warning: x86_64 - paths target ${FRAME_USER}/Steam Frame; use only for testing" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
}

# ---- Tailscale install / update -------------------------------------------

fetch_and_verify() {
  local tarball="tailscale_${TS_VERSION}_${ARCH}.tgz" url live_hash actual
  url="https://pkgs.tailscale.com/stable/${tarball}"
  DLOAD_DIR="$(mktemp -d)"
  say "Downloading ${url}"
  run curl -fsSL -o "${DLOAD_DIR}/${tarball}" "$url" || die "download failed: ${url}"
  if (( DRY_RUN )); then
    say "dry-run: would verify ${tarball} against pinned SHA256 ${TS_SHA256} and the live ${url}.sha256"
    TARBALL_DIR="${DLOAD_DIR}/${tarball%.tgz}"
    return
  fi
  # Pin is authoritative; live .sha256 is a cross-check. Either mismatch aborts.
  live_hash="$(curl -fsSL "${url}.sha256" | tr -d ' \n')" || die "fetch failed: ${url}.sha256"
  [[ "$live_hash" == "$TS_SHA256" ]] || die "pinned SHA256 != live .sha256 for ${tarball} (bump TS_VERSION/TS_SHA256 together)"
  actual="$(sha256sum "${DLOAD_DIR}/${tarball}" | cut -d' ' -f1)"
  [[ "$actual" == "$TS_SHA256" ]] || die "SHA256 mismatch for ${tarball}: got ${actual}, want ${TS_SHA256}"
  say "Checksum verified: ${tarball}"
  TARBALL_DIR="${DLOAD_DIR}/${tarball%.tgz}"
  tar -xzf "${DLOAD_DIR}/${tarball}" -C "$DLOAD_DIR"
  [[ -d "$TARBALL_DIR" ]] || die "unexpected tarball layout: ${tarball}"
}

install_binaries_and_units() {
  if systemctl is-active --quiet tailscaled 2>/dev/null; then run systemctl stop tailscaled; fi
  if systemctl is-enabled --quiet tailscaled 2>/dev/null; then run systemctl disable tailscaled; fi
  # Legacy sysext installs (deck-style) - only if present.
  if [[ -n "$(systemd-sysext list 2>/dev/null | grep '/var/lib/extensions/tailscale' || true)" ]]; then
    run systemctl stop systemd-sysext.service 2>/dev/null || true
    run rm -rf /var/lib/extensions/tailscale 2>/dev/null || true
  fi

  run mkdir -p "$INSTALL_DIR"
  run install -m 0755 "${TARBALL_DIR}/tailscale"  "${INSTALL_DIR}/tailscale"
  run install -m 0755 "${TARBALL_DIR}/tailscaled" "${INSTALL_DIR}/tailscaled"

  printf 'export PATH="$PATH:%s"\n' "$INSTALL_DIR" | run tee /etc/profile.d/tailscale.sh >/dev/null

  run cp -f "${TARBALL_DIR}/systemd/tailscaled.service" "${VALVE_UNIT_DIR}/tailscaled.service"
  if [[ ! -f /etc/default/tailscaled ]]; then
    run cp -f "${TARBALL_DIR}/systemd/tailscaled.defaults" /etc/default/tailscaled
  fi

  # SteamOS atomic-update: keep defaults + PATH files across upgrades.
  run mkdir -p /etc/atomic-update.conf.d
  printf '/etc/default/tailscaled\n/etc/profile.d/tailscale.sh\n' | run tee /etc/atomic-update.conf.d/tailscale.conf >/dev/null

  # nftables override (legacy iptables fails to init on the Frame).
  local dropin="${VALVE_UNIT_DIR}/tailscaled.service.d/override.conf"
  if [[ -f "$dropin" ]]; then run cp -f "$dropin" "${dropin}.bak"; fi
  run mkdir -p "${VALVE_UNIT_DIR}/tailscaled.service.d"
  cat <<EOF | run tee "$dropin" >/dev/null
[Unit]
RequiresMountsFor=${INSTALL_DIR}

[Service]
Environment=TS_DEBUG_FIREWALL_MODE=nftables
ExecStartPre=
ExecStartPre=${INSTALL_DIR}/tailscaled --cleanup
ExecStart=
ExecStart=${INSTALL_DIR}/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --port=\${PORT} \$FLAGS
ExecStopPost=
ExecStopPost=${INSTALL_DIR}/tailscaled --cleanup
EOF

  run systemctl daemon-reload
  run systemctl enable tailscaled
  run systemctl restart tailscaled
  if (( DRY_RUN )); then
    say "dry-run: would assert tailscaled is active (state preserved in /var/lib/tailscale)"
  else
    systemctl is-active --quiet tailscaled || die "tailscaled not active after restart"
    say "tailscaled active (state preserved in /var/lib/tailscale)"
  fi
}

login_tailscale() {
  if (( DRY_RUN )); then
    say "dry-run: would set operator ${FRAME_USER} and run tailscale up if not signed in"
    return 0
  fi
  local state
  state="$(wait_tailscale_state)"
  if [[ "$state" == "Running" ]]; then
    say "Tailscale is signed in."
    return 0
  fi
  if is_interactive; then
    say "Tailscale is not signed in (BackendState=${state}). Starting login; open the URL below in a browser:"
    # Set the operator separately, then `up` with no flags: no flags preserves
    # existing exit-node and other non-default settings.
    run "${INSTALL_DIR}/tailscale" set --operator="${FRAME_USER}" || die "failed to set operator: ${FRAME_USER}"
    if ! run "${INSTALL_DIR}/tailscale" up; then
      say "Login did not complete. Finish login, then rerun: sudo ./frame-tailscale.sh install"
      return 1
    fi
    state="$(wait_tailscale_state)"
    if [[ "$state" != "Running" ]]; then
      say "Login did not complete (BackendState=${state}). Finish login, then rerun: sudo ./frame-tailscale.sh install"
      return 1
    fi
    say "Tailscale is signed in."
    return 0
  fi
  say "Tailscale is not signed in (BackendState=${state}). Finish login on the Frame:"
  say "  sudo ${INSTALL_DIR}/tailscale set --operator=${FRAME_USER}"
  say "  sudo ${INSTALL_DIR}/tailscale up"
  say "Then rerun: sudo ./frame-tailscale.sh install"
  return 1
}

configure_exit_node() {
  # Only after login. Never guess an exit node.
  if (( DRY_RUN )); then
    if [[ -n "$MULLVAD_EXIT_NODE" ]]; then
      say "dry-run: would set exit node to ${MULLVAD_EXIT_NODE} with --exit-node-allow-lan-access=true"
    else
      say "dry-run: would list exit nodes and prompt for one (or print how to set it)"
    fi
    return 0
  fi
  if [[ -z "$MULLVAD_EXIT_NODE" ]]; then
    say "No --exit-node given. Available exit nodes:"
    if ! "${INSTALL_DIR}/tailscale" exit-node list 2>/dev/null | sed 's/^/  /'; then
      say "  (could not list exit nodes)"
    fi
    if is_interactive; then
      local choice=""
      read -r -p "Exit node name/IP (leave blank to skip): " choice || choice=""
      if [[ -z "$choice" ]]; then
        say "Skipped exit node. Set one later with:"
        say "  sudo ${INSTALL_DIR}/tailscale set --exit-node=<name-or-ip> --exit-node-allow-lan-access=true"
        return 0
      fi
      MULLVAD_EXIT_NODE="$choice"
    else
      say "Set one later with:"
      say "  sudo ${INSTALL_DIR}/tailscale set --exit-node=<name-or-ip> --exit-node-allow-lan-access=true"
      return 0
    fi
  fi
  local state; state="$(wait_tailscale_state)"
  if [[ "$state" != "Running" ]]; then
    say "Tailscale not logged in (BackendState=${state}). Finish login, then:"
    say "  sudo ${INSTALL_DIR}/tailscale up"
    say "  sudo ${INSTALL_DIR}/tailscale set --exit-node=${MULLVAD_EXIT_NODE:-<name-or-ip>} --exit-node-allow-lan-access=true"
    return 0
  fi
  # --exit-node-allow-lan-access: without it, exit-node routing takes over
  # the default route and LAN/mDNS (frame.local) goes dark.
  run "${INSTALL_DIR}/tailscale" set --exit-node="$MULLVAD_EXIT_NODE" --exit-node-allow-lan-access=true || die "failed to set exit node: ${MULLVAD_EXIT_NODE} (list with: ${INSTALL_DIR}/tailscale exit-node list)"
  say "Exit node set to ${MULLVAD_EXIT_NODE} (LAN access allowed)"
}

do_install() {
  require_root; require_cmds curl jq sha256sum tar systemctl ip; detect_arch
  fetch_and_verify; install_binaries_and_units
  if login_tailscale; then
    configure_exit_node
  else
    say "Skipping exit node until login completes."
  fi
  install_valve_rules
}

# ---- AS32590 bypass -------------------------------------------------------

fetch_prefixes() { # $1=url $2=family  -> prints validated CIDRs
  local url="$1" family="$2" body
  body="$(curl -fsSL "$url")" || die "fetch failed: $url"
  [[ -n "$body" ]] || die "empty prefix list: $url"
  printf '%s\n' "$body" | grep -E "^[0-9a-fA-F:.]+/[0-9]{1,3}$" || die "no valid ${family} prefixes in $url"
}

valve_rule_present() { # $1=family 4|6, $2=prefix
  local rules; rules="$(ip -"$1" rule show 2>/dev/null || true)"
  grep -qE "pref 2500:.*to $2 lookup main" <<<"$rules" || grep -qE "from all to $2 lookup main" <<<"$rules"
}

install_valve_rules() {
  require_root; require_cmds curl ip
  local v4 v6
  v4="$(fetch_prefixes "$AS32590_IPV4_URL" ipv4)"
  v6="$(fetch_prefixes "$AS32590_IPV6_URL" ipv6)"
  VALVE_TMP="$(mktemp)"

  {
    printf '#!/bin/bash\n# Generated by frame-tailscale.sh from as32590.net lists.\n'
    printf '# AS32590 bypasses the Tailscale/Mullvad exit node via the local gateway.\n'
    printf '# Regenerate: sudo ./frame-tailscale.sh valve-rules\n\n'
    printf 'while ip rule show pref 2500 2>/dev/null | grep -q .; do ip rule del pref 2500 2>/dev/null || break; done\n'
    printf 'while ip -6 rule show pref 2500 2>/dev/null | grep -q .; do ip -6 rule del pref 2500 2>/dev/null || break; done\n'
    while IFS= read -r p; do printf 'ip rule add pref 2500 to %s lookup main\n' "$p"; done <<<"$v4"
    while IFS= read -r p; do printf 'ip -6 rule add pref 2500 to %s lookup main\n' "$p"; done <<<"$v6"
  } > "$VALVE_TMP"
  if (( DRY_RUN )); then say "--- generated ${VALVE_UNIT_DIR}/valve-routes.sh (dry-run preview) ---"; cat "$VALVE_TMP"; fi
  run install -m 0755 "$VALVE_TMP" "${VALVE_UNIT_DIR}/valve-routes.sh"

  cat <<EOF | run tee "${VALVE_UNIT_DIR}/valve-routes.service" >/dev/null
[Unit]
Description=Route Valve (AS32590) IPs via local gateway
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${VALVE_UNIT_DIR}/valve-routes.sh

[Install]
WantedBy=multi-user.target
EOF

  run systemctl daemon-reload
  run systemctl enable valve-routes.service
  run systemctl restart valve-routes.service || die "failed to start valve-routes.service"

  # Apply now, idempotently (boot service re-applies after reboot).
  local p
  # </dev/null: dry-run run() drains stdin; don't let it eat the loop's heredoc.
  while IFS= read -r p; do
    valve_rule_present 4 "$p" || run ip rule add pref 2500 to "$p" lookup main </dev/null
  done <<<"$v4"
  while IFS= read -r p; do
    valve_rule_present 6 "$p" || run ip -6 rule add pref 2500 to "$p" lookup main </dev/null
  done <<<"$v6"
  say "Valve AS32590 bypass: $(grep -c '^ip ' "$VALVE_TMP") rules (IPv4 + IPv6), service enabled"
}

# ---- verify (read-only) ---------------------------------------------------

VERIFY_OK=0 VERIFY_BAD=0
check() { if [[ "$2" == "$3" ]]; then VERIFY_OK=$((VERIFY_OK+1)); say "  ok: $1"; else VERIFY_BAD=$((VERIFY_BAD+1)); say "  FAIL: $1 (got: $2, want: $3)"; fi; }

do_verify() {
  require_cmds curl ip systemctl
  check "arch is arm64" "$(uname -m)" "aarch64"
  check "tailscaled active" "$(systemctl is-active tailscaled 2>/dev/null || echo inactive)" "active"
  check "tailscaled enabled" "$(systemctl is-enabled tailscaled 2>/dev/null || echo disabled)" "enabled"
  check "valve-routes enabled" "$(systemctl is-enabled valve-routes.service 2>/dev/null || echo disabled)" "enabled"
  check "valve-routes active" "$(systemctl is-active valve-routes.service 2>/dev/null || echo inactive)" "active"
  local v4 v6 missing=0 p
  v4="$(curl -fsSL "$AS32590_IPV4_URL" 2>/dev/null || true)"
  v6="$(curl -fsSL "$AS32590_IPV6_URL" 2>/dev/null || true)"
  while IFS= read -r p; do [[ -n "$p" ]] && valve_rule_present 4 "$p" || missing=$((missing+1)); done <<<"$v4"
  while IFS= read -r p; do [[ -n "$p" ]] && valve_rule_present 6 "$p" || missing=$((missing+1)); done <<<"$v6"
  check "all AS32590 rules present (missing=$missing)" "$missing" "0"
  # Check routing: a Valve destination should leave via the LAN gateway,
  # not via tailscale0. Compare gateways: `ip route get` field 3 and
  # the default route's field 3 are the next-hop address.
  local probe
  probe="$(printf '%s\n' "$v4" | head -1 | cut -d/ -f1)"
  if [[ -n "$probe" ]]; then
    local gw want got
    gw="$(ip route get "$probe" 2>/dev/null | awk 'NR==1{print $3}')"
    want="$(ip route show default 2>/dev/null | awk 'NR==1{print $3}')"
    got="$gw"; [[ -n "$gw" && -n "$want" ]] || got="missing"
    check "Valve IP $probe routed via LAN gateway (gw=$gw)" "$got" "$want"
  fi
  if [[ -x "${INSTALL_DIR}/tailscale" ]]; then
    say "  tailscale status:"; "${INSTALL_DIR}/tailscale" status 2>/dev/null | head -5 | sed 's/^/    /' || true
    # LAN access has no flag in `tailscale status --json` (ExitNodeStatus
    # is absent in 1.106.6); prove it by resolving/pinging a LAN name.
    # Skipped when run on a host without LAN mDNS (CI).
    if getent hosts frame.local >/dev/null 2>&1; then
      local lan
      lan="$(ping -c1 -W2 frame.local >/dev/null 2>&1 && echo ok || echo fail)"
      check "LAN/mDNS reachable (frame.local)" "$lan" "ok"
    fi
  fi
  say "verify: ${VERIFY_OK} ok, ${VERIFY_BAD} failed"
  (( VERIFY_BAD == 0 )) || exit 1
}

# ---- check-update (read-only, no root) -------------------------------------

do_check_update() {
  require_cmds curl jq sort tail tr
  local latest tarball sha
  latest="$(curl -fsSL https://pkgs.tailscale.com/stable/?mode=json | jq -r '.TarballsVersion // empty')" || die "fetch failed: https://pkgs.tailscale.com/stable/?mode=json"
  [[ -n "$latest" ]] || die "no TarballsVersion in upstream JSON"
  # Strictly greater only; equal or pinned-ahead counts as current.
  if [[ "$(printf '%s\n%s\n' "$TS_VERSION" "$latest" | sort -V | tail -1)" == "$TS_VERSION" ]]; then
    say "Pinned version ${TS_VERSION} is current (upstream stable: ${latest})."
    return 0
  fi
  tarball="tailscale_${latest}_arm64.tgz"
  sha="$(curl -fsSL "https://pkgs.tailscale.com/stable/${tarball}.sha256" | tr -d ' \n')" || die "fetch failed: https://pkgs.tailscale.com/stable/${tarball}.sha256"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "bad SHA256 from upstream for ${tarball}: ${sha}"
  say "Upstream stable is ${latest} (pinned: ${TS_VERSION}). Bump both lines together:"
  say "  TS_VERSION=\"${latest}\""
  say "  TS_SHA256_ARM64=\"${sha}\""
  say "Then rerun: sudo ./frame-tailscale.sh update"
}

# ---- CLI ------------------------------------------------------------------

usage() {
  cat <<'EOF'
frame-tailscale.sh - install Tailscale on a Steam Frame (SteamOS, immutable root),
route general traffic through a Mullvad exit node, and bypass it for Valve AS32590.

Run on the Frame itself with sudo:
  sudo ./frame-tailscale.sh install [--dry-run] [--exit-node=NAME|IP]

Modes:
  install       Install/update Tailscale, sign in, pick an exit node, install AS32590 rules
  update        Same as install (re-fetch pinned version, restart daemon)
  valve-rules   Regenerate and apply AS32590 rules only
  verify        Read-only checks (services, rules, Valve routing)
  check-update  Read-only; show the new pin if upstream stable is newer (no root)

Options:
  --dry-run              Print every action, touch nothing
  --exit-node=NAME|IP    Set the Mullvad exit node (skip the prompt)
  -h, --help             Show this help

Environment:
  FRAME_USER, TS_VERSION, TS_SHA256, TS_SHA256_ARM64, MULLVAD_EXIT_NODE,
  AS32590_IPV4_URL, AS32590_IPV6_URL, INSTALL_DIR, VALVE_UNIT_DIR

Examples:
  sudo ./frame-tailscale.sh install --dry-run
  sudo ./frame-tailscale.sh install
  sudo ./frame-tailscale.sh install --exit-node=<mullvad-name-or-ip>
  ./frame-tailscale.sh check-update
EOF
}

parse_args() {
  case "${1:-}" in -h|--help) usage; exit 0 ;; esac
  MODE="${1:-install}"; shift || true
  while (( $# )); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --exit-node=*) MULLVAD_EXIT_NODE="${1#--exit-node=}" ;;
      --help|-h) usage; exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac; shift
  done
}

parse_args "$@"
case "$MODE" in
  install|update) do_install ;;
  valve-rules) require_root; require_cmds curl ip; install_valve_rules ;;
  verify) do_verify ;;
  check-update) do_check_update ;;
  *) die "unknown mode: $MODE (install|update|valve-rules|verify|check-update)" ;;
esac
