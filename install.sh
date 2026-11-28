#!/usr/bin/env bash
# One-command installer for 3x-ui-wdtt Linux amd64 releases.
set -Eeuo pipefail

REPOSITORY="ildarmaga/wdtt"
INSTALL_ROOT="${XUI_INSTALL_ROOT:-/usr/local/x-ui}"
SERVICE_NAME="x-ui"
ARCHIVE=""
VERSION="${XUI_VERSION:-latest}"
ADOPT_EXISTING=0
usage() { echo "Usage: install.sh [--archive FILE] [VERSION|latest]"; }
while (($#)); do
  case "$1" in
    --archive) (($# >= 2)) || { usage >&2; exit 2; }; ARCHIVE=$2; shift 2 ;;
    --adopt-existing) ADOPT_EXISTING=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) VERSION=$1; shift ;;
  esac
done
fail() { echo "install: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || fail 'run as root (for example: sudo bash install.sh)'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || fail 'only Linux amd64 is supported by this release'

command -v apt-get >/dev/null || fail 'Debian/Ubuntu apt-get is required to install/check prerequisites'
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl tar gzip coreutils jq nftables iproute2 iptables
for cmd in curl tar sha256sum systemctl nft ip; do command -v "$cmd" >/dev/null || fail "required command missing: $cmd"; done

# Ensure TUN is available before replacing any files. Forwarding is persisted
# in its own IPv4-only sysctl file and takes effect immediately. Do not run
# sysctl --system here: it can apply unrelated host configuration.
mkdir -p /dev/net
if [[ ! -c /dev/net/tun ]]; then modprobe tun 2>/dev/null || true; fi
[[ -c /dev/net/tun ]] || fail 'TUN device unavailable (/dev/net/tun); enable TUN in the VPS/kernel'
install -d -m 0755 /etc/sysctl.d
cat >/etc/sysctl.d/90-x-ui-forwarding.conf <<'SYSCTL'
net.ipv4.ip_forward=1
SYSCTL
sysctl -p /etc/sysctl.d/90-x-ui-forwarding.conf >/dev/null

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
github_token="${XUI_GITHUB_TOKEN:-}"
provided_github_token="$github_token"
if [[ -z $github_token && -r /etc/x-ui/github-token ]]; then github_token=$(< /etc/x-ui/github-token); fi
github_header=""
if [[ -n $github_token ]]; then
  github_header="$tmp/github-header"
  (umask 077; printf 'Authorization: Bearer %s\n' "$github_token" >"$github_header")
  unset github_token
  github_curl() { curl -H "@$github_header" "$@"; }
else
  github_curl() { curl "$@"; }
fi
github_asset_download() {
  local url=$1 dest=$2 status location
  if [[ -z $github_header ]]; then curl -fL --retry 3 "$url" -o "$dest"; return; fi
  # Authenticate only the first request. GitHub redirects private assets to a
  # signed object URL; fetch that URL separately so the bearer token cannot
  # follow the redirect to the storage host.
  status=$(github_curl -sS -D "$tmp/asset-headers" -o /dev/null --max-redirs 0 -w '%{http_code}' "$url" || true)
  location=$(awk 'BEGIN{IGNORECASE=1} /^Location:/ {sub(/^[^:]*:[[:space:]]*/, ""); sub(/\r$/, ""); value=$0} END{print value}' "$tmp/asset-headers")
  [[ $status =~ ^30[12378]$ && $location == https://* ]] || fail "private release asset request failed (HTTP ${status})"
  curl -fL --retry 3 "$location" -o "$dest"
}
if [[ -z $ARCHIVE ]]; then
  if [[ $VERSION == latest ]]; then
    releases=$(github_curl -fsSL "https://api.github.com/repos/${REPOSITORY}/releases?per_page=100") || fail 'could not list releases'
    VERSION=$(jq -r '[.[] | select(.prerelease == false and (.tag_name | startswith("panel-v"))) | select(([.assets[].name] | index("xui-wdtt-linux-amd64.tar.gz")) and ([.assets[].name] | index("xui-wdtt-linux-amd64.tar.gz.sha256")) and ([.assets[].name] | index("update.sh")) and ([.assets[].name] | index("update.sh.sha256")))] | .[0].tag_name // empty' <<<"$releases")
    [[ -n $VERSION ]] || fail 'could not resolve latest compatible panel release'
  elif [[ $VERSION != panel-v* ]]; then
    fail 'release tags must use the panel-v prefix (for example panel-v1.0.0)'
  fi
  base="https://github.com/${REPOSITORY}/releases/download/${VERSION}"
  github_asset_download "$base/xui-wdtt-linux-amd64.tar.gz" "$tmp/release.tar.gz"
  github_asset_download "$base/xui-wdtt-linux-amd64.tar.gz.sha256" "$tmp/release.tar.gz.sha256"
  expected=$(awk 'NR == 1 {print $1}' "$tmp/release.tar.gz.sha256")
  [[ $expected =~ ^[[:xdigit:]]{64}$ ]] || fail 'invalid release archive checksum file'
  actual=$(sha256sum "$tmp/release.tar.gz" | awk '{print $1}')
  [[ ${expected,,} == ${actual,,} ]] || fail 'release archive checksum verification failed'
  ARCHIVE="$tmp/release.tar.gz"
fi
[[ -f $ARCHIVE ]] || fail "archive not found: $ARCHIVE"
mkdir "$tmp/unpack"
tar -xzf "$ARCHIVE" -C "$tmp/unpack"
payload="$tmp/unpack"
[[ -x "$payload/x-ui" && -x "$payload/xray-linux-amd64" && -x "$payload/x-ui-wdtt" && -s "$payload/geoip.dat" && -s "$payload/geosite.dat" ]] || fail 'archive is missing required panel, menu, Xray, or geo data files'

# Refuse to take over an unrelated existing service. Existing 3x-ui installs
# are upgraded in place: database, settings, certificates and custom geo data
# are retained; only the two executables are atomically replaced.
if [[ -e "$INSTALL_ROOT/x-ui" && ! -f "$INSTALL_ROOT/.wdtt-managed-install" ]]; then
  known_service=0
  if [[ $ADOPT_EXISTING -eq 1 && -f /etc/systemd/system/x-ui.service ]] && grep -Eq "^ExecStart=${INSTALL_ROOT//\//\\/}/x-ui([[:space:]]|$)" /etc/systemd/system/x-ui.service; then
    known_service=1
  fi
  [[ $known_service -eq 1 ]] || fail "unmanaged installation at $INSTALL_ROOT; pass --adopt-existing only for a known current x-ui.service (ExecStart=$INSTALL_ROOT/x-ui)"
fi
was_active=0
if systemctl is-active --quiet "$SERVICE_NAME"; then was_active=1; systemctl stop "$SERVICE_NAME"; fi
install -d -m 0755 "$INSTALL_ROOT/bin" /usr/local/bin /etc/x-ui /var/log/x-ui
# Keep the existing executables and unit until the replacement service has
# restarted successfully. The EXIT handler restores them after any failure.
backup="$tmp/backup"
mkdir -p "$backup/bin"
for path in "$INSTALL_ROOT/x-ui" "$INSTALL_ROOT/bin/xray-linux-amd64" /etc/systemd/system/x-ui.service /usr/local/bin/x-ui-wdtt "$INSTALL_ROOT/.wdtt-managed-install"; do
  [[ ! -e $path ]] || cp -a --parents "$path" "$backup"
done
rollback() {
  rc=$?
  if [[ $rc -ne 0 && -d $backup ]]; then
    for path in "$INSTALL_ROOT/x-ui" "$INSTALL_ROOT/bin/xray-linux-amd64" /etc/systemd/system/x-ui.service /usr/local/bin/x-ui-wdtt "$INSTALL_ROOT/.wdtt-managed-install"; do rm -f "$path"; done
    [[ ! -e "$backup$INSTALL_ROOT/x-ui" ]] || cp -a "$backup$INSTALL_ROOT/x-ui" "$INSTALL_ROOT/x-ui"
    [[ ! -e "$backup$INSTALL_ROOT/bin/xray-linux-amd64" ]] || cp -a "$backup$INSTALL_ROOT/bin/xray-linux-amd64" "$INSTALL_ROOT/bin/xray-linux-amd64"
    [[ ! -e "$backup/etc/systemd/system/x-ui.service" ]] || cp -a "$backup/etc/systemd/system/x-ui.service" /etc/systemd/system/x-ui.service
    [[ ! -e "$backup/usr/local/bin/x-ui-wdtt" ]] || cp -a "$backup/usr/local/bin/x-ui-wdtt" /usr/local/bin/x-ui-wdtt
    [[ ! -e "$backup$INSTALL_ROOT/.wdtt-managed-install" ]] || cp -a "$backup$INSTALL_ROOT/.wdtt-managed-install" "$INSTALL_ROOT/.wdtt-managed-install"
    systemctl daemon-reload || true
    if [[ $was_active -eq 1 ]]; then systemctl start "$SERVICE_NAME" || true; else systemctl stop "$SERVICE_NAME" || true; fi
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap rollback EXIT
install -m 0755 "$payload/x-ui" "$INSTALL_ROOT/x-ui.new"
install -m 0755 "$payload/xray-linux-amd64" "$INSTALL_ROOT/bin/xray-linux-amd64.new"
install -m 0755 "$payload/x-ui-wdtt" /usr/local/bin/x-ui-wdtt.new
mv -f "$INSTALL_ROOT/x-ui.new" "$INSTALL_ROOT/x-ui"
mv -f "$INSTALL_ROOT/bin/xray-linux-amd64.new" "$INSTALL_ROOT/bin/xray-linux-amd64"
mv -f /usr/local/bin/x-ui-wdtt.new /usr/local/bin/x-ui-wdtt
for data in geoip.dat geosite.dat; do
  [[ -e "$INSTALL_ROOT/bin/$data" ]] || install -m 0644 "$payload/$data" "$INSTALL_ROOT/bin/$data"
done
printf '%s\n' "$REPOSITORY" >"$INSTALL_ROOT/.wdtt-managed-install"

cat >/etc/systemd/system/x-ui.service <<UNIT
[Unit]
Description=3x-ui-wdtt panel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$INSTALL_ROOT
ExecStart=$INSTALL_ROOT/x-ui
Restart=on-failure
RestartSec=5s
Environment=XRAY_VMESS_AEAD_FORCED=false
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null
systemctl restart "$SERVICE_NAME"
systemctl is-active --quiet "$SERVICE_NAME" || fail 'service did not remain active after restart; previous installation restored'
# Persist only a token supplied for this successful install. Existing stored
# credentials may be used for downloads, but are never rewritten implicitly.
if [[ -n $provided_github_token ]]; then
  token_tmp="/etc/x-ui/.github-token.tmp.$$"
  (umask 077; printf '%s' "$provided_github_token" >"$token_tmp")
  chown root:root "$token_tmp"
  chmod 0600 "$token_tmp"
  mv -f "$token_tmp" /etc/x-ui/github-token
fi
unset provided_github_token
trap - EXIT
rm -rf "$tmp"
echo "Installed 3x-ui-wdtt at $INSTALL_ROOT; service: systemctl status $SERVICE_NAME"
