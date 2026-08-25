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
  cargo # Temporary until next Debian release

# Temporary until next Debian release
curl -L --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh | bash
cargo binstall --no-confirm --root /usr/local just

# Install BWS
BWS_BIN_DIR="/usr/local/bin"
DOWNLOAD_DIR="$(mktemp -d)"
trap 'rm -rf "$DOWNLOAD_DIR"' 0

BWS_ZIP="$DOWNLOAD_DIR/bws.zip"

# See https://github.com/bitwarden/sdk-sm/releases (use 'bws CLI')
DOWNLOAD_LINK='https://github.com/bitwarden/sdk-sm/releases/download/bws-v2.1.0/bws-x86_64-unknown-linux-gnu-2.1.0.zip'
DOWNLOAD_SHA='ba8233c3a4aee5d43e3c73bbd04d99e9bc5aba13bbbfd06d89b073abe732b860'

wget -q -O "$BWS_ZIP" "$DOWNLOAD_LINK" >/dev/null || {
  echo "Error: Could not download bws." >&2
  exit 1
}

echo "$DOWNLOAD_SHA  $BWS_ZIP" | sha256sum -c - >/dev/null || {
  echo "Error: SHA256 checksum mismatch for bws binary!" >&2
  exit 1
}

mkdir -p "$BWS_BIN_DIR"
unzip -qq "$BWS_ZIP" -d "$BWS_BIN_DIR" >/dev/null
chmod 755 "$BWS_BIN_DIR/bws"
rm -rf "$DOWNLOAD_DIR"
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

# Sysctl
mkdir -p /etc/sysctl.d
cat >/etc/sysctl.d/89-rootless-podman.conf <<'EOF'
net.ipv4.ip_unprivileged_port_start = 80
EOF

# ULA generation
mkdir -p /etc/environment.d
basenc -w 0 --base16 </dev/urandom | head -c 10 | tr '[:upper:]' '[:lower:]' | sed -E 's/(.{2})(.{4})(.{4})/ULA=fd\1:\2:\3/' >/etc/environment.d/10-podman-ula.conf

# Git
git config --system init.defaultBranch main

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
# Reboot
# -------------------------------------------
REBOOT="${REBOOT:-true}"
if [ "$REBOOT" = "true" ]; then
  echo "Rebooting in ten seconds..."
  shutdown -r +0.2
fi
