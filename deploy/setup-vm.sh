#!/bin/bash
# One-time server setup. deploy.sh --setup uploads it with the files
# it installs to a private folder and runs it as root. Safe to re-run.
set -euo pipefail

die() { echo "setup-vm.sh: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root"
cd "$(dirname "$0")"
command -v systemctl >/dev/null 2>&1 || die "needs systemd"
[ -f relay-hub.service ] || die "missing relay-hub.service"

if ! id relay >/dev/null 2>&1; then
  useradd --system --home /var/lib/relay-hub --shell /usr/sbin/nologin relay
fi
install -d -o relay -g relay -m 700 /var/lib/relay-hub
install -d -o root -g relay -m 750 /etc/relay-hub

if [ -f relay-hub.env ]; then
  if [ -f /etc/relay-hub/env ]; then grep '^RELAY_FIXER_' /etc/relay-hub/env >> relay-hub.env || true; fi
  install -o root -g relay -m 640 relay-hub.env /etc/relay-hub/env
  rm -f relay-hub.env
fi
[ -f /etc/relay-hub/env ] || die "missing relay-hub.env"

# Automatic security updates.
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq unattended-upgrades curl python3 openssl >/dev/null
else
  echo "setup-vm.sh: no apt-get; enable automatic updates yourself"
fi

# Open HTTPS when ufw is active.
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  ufw allow 443/tcp
fi

install -m 644 relay-hub.service /etc/systemd/system/relay-hub.service
rm -f relay-hub.service
systemctl daemon-reload
systemctl enable relay-hub

# Automatic hub updates.
if [ -f relay-hub-update ]; then
  install -D -m 644 signing.pub /usr/local/share/relay-hub/signing.pub
  install -m 755 relay-hub-update /usr/local/sbin/relay-hub-update
  install -m 644 relay-hub-update.service relay-hub-update.timer /etc/systemd/system/
  rm -f relay-hub-update relay-hub-update.service relay-hub-update.timer
  systemctl daemon-reload
  systemctl enable --now relay-hub-update.timer
fi
echo "setup done"
