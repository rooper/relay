#!/bin/bash
# Build the hub and install it on a Linux server with systemd.
#
#   deploy/deploy.sh --setup   first install; prints the app settings
#   deploy/deploy.sh           build, upload, restart
#   deploy/deploy.sh --pin     print the app settings
#   deploy/deploy.sh --fixer   let the hub start the fixer (token: .secrets/fixer-token)
#   add -n to print commands without running them
#
# Settings (environment, else .secrets/deploy.env):
#   RELAY_HOST   server IP or name; the app uses https://RELAY_HOST (TCP 443)
#   RELAY_SSH    ssh target with root or sudo, e.g. root@203.0.113.5
#   GCP_PROJECT GCP_ZONE GCP_VM   instead of RELAY_SSH: GCP VM over IAP
#   RELAY_ARCH   amd64 (default) or arm64
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "deploy.sh: $*" >&2; exit 1; }
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit "${1:-0}"; }

setup=0 pin=0 fixer=0 dry=0
for a in "$@"; do
  case $a in
    --setup) setup=1 ;;
    --pin) pin=1 ;;
    --fixer) fixer=1 ;;
    -n|--dry-run) dry=1 ;;
    -h|--help) usage ;;
    *) die "unknown argument: $a (see -h)" ;;
  esac
done

# Environment overrides .secrets/deploy.env.
vars="RELAY_HOST RELAY_SSH RELAY_ARCH GCP_PROJECT GCP_ZONE GCP_VM"
from_env=$(for v in $vars; do if [ -n "${!v:-}" ]; then declare -p "$v"; fi; done)
if [ -f .secrets/deploy.env ]; then . .secrets/deploy.env; fi
eval "$from_env"

need() { for v in "$@"; do [ -n "${!v:-}" ] || die "set $v (environment or .secrets/deploy.env)"; done; }

# Print a command in dry-run mode, else run it.
run() {
  if [ "$dry" = 0 ]; then "$@"; return; fi
  local out='+' a
  for a in "$@"; do
    case $a in
      *\'*) a=$(printf %q "$a") ;;
      ''|*[!A-Za-z0-9_./:@=+,-]*) a="'$a'" ;;
    esac
    out="$out $a"
  done
  echo "$out"
}

if [ -n "${GCP_PROJECT:-}${GCP_ZONE:-}${GCP_VM:-}" ]; then
  [ -z "${RELAY_SSH:-}" ] || die "set RELAY_SSH or GCP_PROJECT/GCP_ZONE/GCP_VM, not both"
  need GCP_PROJECT GCP_ZONE GCP_VM
  dest=$GCP_VM
  remote() { run gcloud compute ssh "$GCP_VM" --project "$GCP_PROJECT" --zone "$GCP_ZONE" --tunnel-through-iap --quiet --command "$1"; }
  upload() { run gcloud compute scp --project "$GCP_PROJECT" --zone "$GCP_ZONE" --tunnel-through-iap --quiet "$@"; }
else
  [ -n "${RELAY_SSH:-}" ] || die "set RELAY_SSH, or GCP_PROJECT GCP_ZONE GCP_VM (environment or .secrets/deploy.env)"
  dest=$RELAY_SSH
  remote() { run ssh "$RELAY_SSH" "$1"; }
  upload() { run scp "$@"; }
fi

# Remote commands prefix root ones with $S: sudo, or nothing when logged in as root.
asroot='S=; [ "$(id -u)" -eq 0 ] || S=sudo;'
fingerprint="$asroot"' $S test -f /var/lib/relay-hub/tls.crt && $S /usr/local/bin/relay-hub fingerprint --data /var/lib/relay-hub'

settings() {
  need RELAY_HOST
  local pin
  if [ "$dry" = 1 ]; then
    remote "$fingerprint"
    pin='<sha256>'
  else
    pin=$(remote "$fingerprint" | tr -d '\r' | grep -E '^[0-9a-f]{64}$' | tail -n 1) ||
      die "no certificate on the server; check: systemctl status relay-hub"
  fi
  echo "Relay > Settings:"
  echo "  Hub URL              https://$RELAY_HOST"
  echo "  Token                pbcopy < .secrets/hub-token"
  echo "  Certificate SHA-256  $pin"
}

if [ "$pin" = 1 ]; then
  settings
  exit 0
fi

if [ "$fixer" = 1 ]; then
  repo=${RELAY_FIXER_REPO:-$(git remote get-url origin | sed -E 's#^.*github\.com[:/]##; s#\.git$##')}
  token=$(tr -d '[:space:]' < .secrets/fixer-token) || die "put the GitHub token in .secrets/fixer-token"
  case $token in github_pat_*[!A-Za-z0-9_]*) die ".secrets/fixer-token isn't a GitHub token" ;; github_pat_*) ;; *) die ".secrets/fixer-token isn't a fine-grained GitHub token" ;; esac
  chmod 600 .secrets/fixer-token
  # Over stdin, so the token is in no command line.
  { printf 'repo=%s token=%s\n' "$repo" "$token"; cat <<'REMOTE'
set -euo pipefail
umask 077
f=/etc/relay-hub/env
grep -v '^RELAY_FIXER_' "$f" > "$f.new"
printf 'RELAY_FIXER_REPO=%s\nRELAY_FIXER_TOKEN=%s\n' "$repo" "$token" >> "$f.new"
chown root:relay "$f.new" && chmod 640 "$f.new" && mv "$f.new" "$f"
systemctl restart relay-hub && sleep 2 && systemctl is-active relay-hub
REMOTE
  } | remote "$asroot"' $S bash -s'
  echo "==> the hub starts the fixer in $repo"
  exit 0
fi

arch=${RELAY_ARCH:-amd64}
case $arch in amd64|arm64) ;; *) die "RELAY_ARCH must be amd64 or arm64" ;; esac
bin=bin/relay-hub-linux-$arch

echo "==> building linux/$arch"
(cd hub && run env GOTOOLCHAIN=auto CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -ldflags="-s -w -X main.version=$(git rev-parse --short=12 HEAD:hub)" -o "$bin" ./cmd/relay-hub)

# A private folder: other users of the server can't swap what root installs.
if [ "$dry" = 1 ]; then
  tmp='<tmp>'
else
  tmp=$(remote 'mktemp -d /tmp/relay.XXXXXXXXXX' | tr -d '\r' | grep -E '^/tmp/relay\.[A-Za-z0-9]+$' | tail -n 1) || die "can't make a folder on the server"
fi

if [ "$setup" = 1 ]; then
  if [ ! -s .secrets/hub-token ]; then
    echo "==> creating .secrets/hub-token"
    if [ "$dry" = 0 ]; then
      (umask 077 && mkdir -p .secrets && openssl rand -hex 32 > .secrets/hub-token)
    fi
  fi
  echo "==> writing .secrets/relay-hub.env"
  if [ "$dry" = 0 ]; then
    token=$(tr -d '[:space:]' < .secrets/hub-token)
    [ -n "$token" ] || die ".secrets/hub-token is empty"
    (umask 077 && printf 'RELAY_TOKEN=%s\n' "$token" > .secrets/relay-hub.env)
    chmod 600 .secrets/relay-hub.env
    unset token
  fi
  echo "==> uploading setup files"
  upload deploy/setup-vm.sh deploy/relay-hub.service deploy/relay-hub-update deploy/relay-hub-update.service deploy/relay-hub-update.timer deploy/signing.pub .secrets/relay-hub.env "$dest:$tmp/"
  remote "$asroot \$S bash $tmp/setup-vm.sh"
fi

echo "==> uploading binary"
upload "hub/$bin" "$dest:$tmp/relay-hub"
remote "$asroot \$S install -m 755 $tmp/relay-hub /usr/local/bin/relay-hub && rm -r $tmp"' && $S systemctl restart relay-hub && sleep 2 && systemctl is-active relay-hub'
echo "==> deployed"

if [ "$setup" = 1 ]; then
  settings
fi
