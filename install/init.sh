#!/usr/bin/env bash
set -euo pipefail

# ─────────────────────────────────────────────
# Package update, upgrade, and installation
# ─────────────────────────────────────────────
echo "Starting package update, upgrade, and installation..."

apt-get update -y -qq
apt-get upgrade -y -qq

# Podman
apt-get install -y -qq \
  podman \
  passt \
  uidmap \
  aardvark-dns

# General
apt-get install -y -qq \
  ripgrep \
  just \
  jq \
  unzip \
  rsync \
  git

echo "Done."
echo ""

# ─────────────────────────────────────────────
# File writes
# ─────────────────────────────────────────────
echo "Starting file writes..."

mkdir -p /etc/ssh/sshd_config.d
cat >/etc/ssh/sshd_config.d/ssh-hardening.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
Port 2222
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
MaxAuthTries 4
AllowTcpForwarding no
X11Forwarding no
AllowAgentForwarding no
AuthorizedKeysFile .ssh/authorized_keys
EOF

mkdir -p /etc/sysctl.d
cat >/etc/sysctl.d/89-rootless-podman.conf <<'EOF'
net.ipv4.ip_unprivileged_port_start = 22
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF

echo "Done."
echo ""

# ─────────────────────────────────────────────
# Repository installation
# ─────────────────────────────────────────────
echo "Starting repository installation..."

REPO_URL="https://codeberg.org/tobilinz/podman-starter"
BRANCH="main"
curl -fsSL "$REPO_URL/raw/branch/$BRANCH/install/install-repository.sh" | bash "$REPO_URL" "$BRANCH"

echo "Done."
echo ""

# ─────────────────────────────────────────────
# ULA generation
# ─────────────────────────────────────────────
echo "Starting ULA generation..."

mkdir -p /etc/containers
basenc -w 0 --base16 </dev/urandom | head -c 10 | sed -E 's/(.{2})(.{4})(.{4})/ULA=fd\1:\2:\3/' >/etc/containers/ip

echo "Done."
echo ""

# ─────────────────────────────────────────────
# Reboot
# ─────────────────────────────────────────────
echo "Rebooting..."
reboot
