#!/usr/bin/env bash
set -euo pipefail

# ─────────────────────────────────────────────
# Package update, upgrade, and installation
# ─────────────────────────────────────────────
echo ""
echo "Starting package update, upgrade, and installation..."
echo ""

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
  rsync \
  git

echo ""
echo "Done."
echo ""

# ─────────────────────────────────────────────
# File writes
# ─────────────────────────────────────────────
echo ""
echo "Starting file writes..."
echo ""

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

echo ""
echo "Done."
echo ""

# ─────────────────────────────────────────────
# Repository installation
# ─────────────────────────────────────────────
echo ""
echo "Starting file writes..."
echo ""

REPO_URL="tobilinz/podman-starter"
BRANCH="main"

CLONE="$(mktemp -d)"
trap 'rm -rf "$CLONE"' EXIT
cd "$CLONE"

git clone --branch main --depth 1 https://codeberg.org/tobilinz/podman-starter.git "$CLONE"
# Git 2.49+
# git clone --revision main --depth 1 https://codeberg.org/tobilinz/podman-starter.git "$CLONE"

cp -f "$CLONE"/README /etc/motd
cp -f "$CLONE"/bws-driver /usr/local/bin/

rsync --recursive "$CLONE"/root/ /root/
rsync --recursive "$CLONE"/skel/ /etc/skel/
rsync --recursive "$CLONE"/just/ /usr/local/share/just/
rsync --recursive "$CLONE"/templates/ /etc/containers/systemd/users/

mkdir -p /etc/containers
basenc -w 0 --base16 </dev/urandom | head -c 10 | sed -E 's/(.{2})(.{4})(.{4})/ULA=fd\1:\2:\3/' >/etc/containers/ip

echo ""
echo "Done."
echo ""

# ─────────────────────────────────────────────
# Reboot
# ─────────────────────────────────────────────
echo "Rebooting..."
reboot
