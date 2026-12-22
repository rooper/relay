#!/bin/bash
# One-time server setup. deploy.sh --setup uploads it to /tmp with
# relay-hub.service and relay-hub.env and runs it as root. Safe to re-run.
set -euo pipefail

die() { echo "setup-vm.sh: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root"
command -v systemctl >/dev/null 2>&1 || die "needs systemd"
[ -f /tmp/relay-hub.service ] || die "missing /tmp/relay-hub.service"

if ! id relay >/dev/null 2>&1; then
  useradd --system --home /var/lib/relay-hub --shell /usr/sbin/nologin relay
fi
install -d -o relay -g relay -m 700 /var/lib/relay-hub
install -d -o root -g relay -m 750 /etc/relay-hub

if [ -f /tmp/relay-hub.env ]; then
  install -o root -g relay -m 640 /tmp/relay-hub.env /etc/relay-hub/env
  rm -f /tmp/relay-hub.env
fi
[ -f /etc/relay-hub/env ] || die "missing /tmp/relay-hub.env"

# Automatic security updates.
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq unattended-upgrades curl python3 >/dev/null
else
  echo "setup-vm.sh: no apt-get; enable automatic updates yourself"
fi

# Open HTTPS when ufw is active.
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  ufw allow 443/tcp
fi

install -m 644 /tmp/relay-hub.service /etc/systemd/system/relay-hub.service
rm -f /tmp/relay-hub.service
systemctl daemon-reload
systemctl enable relay-hub

# Automatic hub updates.
if [ -f /tmp/relay-hub-update ]; then
  install -m 755 /tmp/relay-hub-update /usr/local/sbin/relay-hub-update
  install -m 644 /tmp/relay-hub-update.service /tmp/relay-hub-update.timer /etc/systemd/system/
  rm -f /tmp/relay-hub-update /tmp/relay-hub-update.service /tmp/relay-hub-update.timer
  systemctl daemon-reload
  systemctl enable --now relay-hub-update.timer
fi
echo "setup done"
