#!/bin/sh
set -eu

# -------------------------------------------
# Package update, upgrade, and installation
# -------------------------------------------
echo "Starting package update, upgrade, and installation..."

export DEBIAN_FRONTEND=noninteractive

# System update
apt-get update -y -qq
apt-get upgrade -y -qq -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"

# Podman
apt-get install -y -qq \
  podman \
  passt \
  uidmap \
  aardvark-dns

# General
apt-get install -y -qq \
  vim \
  ripgrep \
  jq \
  unzip \
  rsync \
  systemd-container \
  git \
  wget \
  python3 \
  nftables

INSTALL_BIN_DIR="${INSTALL_BIN_DIR:-/usr/local/bin}"

# install_release_binary <download_link> <download_sha> <binary_name> <extraction_command>
#
# The extraction command is eval'd with three variables in scope:
#   $archive - path to the downloaded file
#   $dest    - directory to extract into
#   $binary  - path to the extracted binary. Default: "$dest/$binary_name"
# Quote it in single quotes at the call site so they expand here, not there.
install_binary() (
  download_link="$1"
  download_sha="$2"
  binary_name="$3"
  extraction_command="$4"

  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' EXIT
  trap 'exit 1' HUP INT TERM

  archive="$work_dir/$binary_name"
  dest="$work_dir/extracted"
  binary="$dest/$binary_name"
  mkdir -p "$dest"

  wget -q --https-only -O "$archive" "$download_link" || {
    echo "Error: Could not download $binary_name." >&2
    exit 1
  }

  echo "$download_sha  $archive" | sha256sum -c - >/dev/null || {
    echo "Error: SHA256 checksum mismatch for $binary_name!" >&2
    exit 1
  }

  eval "$extraction_command" || {
    echo "Error: Could not extract $binary_name." >&2
    exit 1
  }

  mkdir -p "$INSTALL_BIN_DIR"
  install -m 0755 "$binary" "$INSTALL_BIN_DIR/$binary_name"
)

# Install Just
# Temporary until next Debian release
install_binary \
  'https://github.com/casey/just/releases/download/1.58.0/just-1.58.0-x86_64-unknown-linux-musl.tar.gz' \
  '4a5cc2f53e6f0f8c59092a6cc38291eb729d46a7dd95d3ae582008881b84931d' \
  'just' \
  'tar -xzf "$archive" -C "$dest"'

# Install BWS
# See https://github.com/bitwarden/sdk-sm/releases (use 'bws CLI')
install_binary \
  'https://github.com/bitwarden/sdk-sm/releases/download/bws-v2.1.0/bws-x86_64-unknown-linux-gnu-2.1.0.zip' \
  'ba8233c3a4aee5d43e3c73bbd04d99e9bc5aba13bbbfd06d89b073abe732b860' \
  'bws' \
  'unzip -qq "$archive" -d "$dest"'

echo "Done."
echo ""

# -------------------------------------------
# Repository installation
# -------------------------------------------
echo "Starting repository installation..."

BRANCH="${BRANCH:-main}"
REPO_URL="${REPO_URL:-https://codeberg.org/tobilinz/podman-starter}"

CLONE="$(mktemp -d)"
trap 'rm -rf "$CLONE"' 0

git clone --branch "$BRANCH" --depth 1 "$REPO_URL.git" "$CLONE"
rsync -a "$CLONE"/src/ /

rm -rf "$CLONE"
trap - 0

echo "Done."
echo ""

# -------------------------------------------
# File writes
# -------------------------------------------
echo "Starting file writes..."

# SSH configuration
mkdir -p /etc/ssh/sshd_config.d
cat >/etc/ssh/sshd_config.d/ssh-hardening.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
Port 2222
KbdInteractiveAuthentication no
MaxAuthTries 4
X11Forwarding no
AllowAgentForwarding no
AuthorizedKeysFile .ssh/authorized_keys
EOF
sshd -t

# nftables
cat >/etc/nftables.conf <<'EOF'
include "/etc/nftables/podman.nft"
EOF
systemctl enable nftables.service

# ULA generation
mkdir -p /etc/environment.d
basenc -w 0 --base16 </dev/urandom | head -c 10 | tr '[:upper:]' '[:lower:]' | sed -E 's/(.{2})(.{4})(.{4})/ULA=fd\1:\2:\3/' >/etc/environment.d/10-podman-ula.conf

# Git
git config --system init.defaultBranch main

# Hide PIDs
if ! grep -q 'hidepid' /etc/fstab; then
  echo 'proc /proc proc defaults,hidepid=invisible,gid=proc 0 0' >> /etc/fstab
  groupadd -f -r proc
  mount -o remount,hidepid=invisible,gid=proc /proc
fi

# iptables removal
# Netavark is pinned to its nftables driver by the containers.conf.d drop-in
# installed above, and the host ruleset is nftables, so nothing here needs
# iptables. Only purge when iptables is the single package that would go --
# otherwise leave it alone and say why.
if dpkg-query -W -f='${Status}' iptables 2>/dev/null | grep -q 'install ok installed'; then
  removals="$(apt-get -s purge iptables 2>/dev/null | sed -n 's/^Remv \([^ ]*\).*/\1/p')"
  unexpected="$(echo "$removals" | grep -vxE 'iptables|iptables-persistent|netfilter-persistent' || true)"

  if [ -z "$unexpected" ]; then
    apt-get purge -y -qq iptables
  else
    echo "Warning: leaving iptables installed, other packages need it:" >&2
    echo "$unexpected" >&2
  fi
fi

# Kernel modules
# The allowlist, the blacklist and the (disabled) freeze service arrive with the
# repository. The blacklist only takes effect during early boot if it is also in
# the initramfs.
if command -v update-initramfs >/dev/null 2>&1; then
  update-initramfs -u -k all || echo "Warning: could not rebuild the initramfs." >&2
fi
systemctl daemon-reload

echo "Done."
echo ""

# -------------------------------------------
# Reboot
# -------------------------------------------
REBOOT="${REBOOT:-true}"
if [ "$REBOOT" = "true" ]; then
  echo "Rebooting in one minute..."
  shutdown -r +1
fi
