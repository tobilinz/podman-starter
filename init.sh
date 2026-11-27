#!/bin/sh
set -eu

# ------------------------------------------------------------------------------
# Architecture detection
# ------------------------------------------------------------------------------
#
# The userland architecture, not 'uname -m': a 32-bit ARM OS image may run a
# 64-bit kernel, so the kernel reports aarch64 while the binaries must be armhf.

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64) ARCH_TRIPLE='x86_64' ;;
  arm64) ARCH_TRIPLE='aarch64' ;;
  *)
    echo "Error: unsupported architecture '$ARCH'." \
      "Only amd64 and arm64 are supported." >&2
    exit 1
    ;;
esac

# ------------------------------------------------------------------------------
# Package update, upgrade, and installation
# ------------------------------------------------------------------------------

echo "Starting package update, upgrade, and installation..."

export DEBIAN_FRONTEND=noninteractive

# System update
apt-get update -y -qq
apt-get upgrade -y -qq \
  -o Dpkg::Options::="--force-confdef" \
  -o Dpkg::Options::="--force-confold"

# The package list comes from the repository, so git has to come first
apt-get install -y -qq git

BRANCH="${BRANCH:-main}"
REPO_URL="${REPO_URL:-https://codeberg.org/tobilinz/podman-starter}"

CLONE="$(mktemp -d)"
trap 'rm -rf "$CLONE"' 0
trap 'exit 1' HUP INT TERM

git clone --branch "$BRANCH" --depth 1 "$REPO_URL.git" "$CLONE"

# Packages, without the comments and blank lines of packages.txt
sed 's/#.*//' "$CLONE/packages.txt" | xargs apt-get install -y -qq

INSTALL_BIN_DIR="${INSTALL_BIN_DIR:-/usr/local/bin}"

# install_binary <download_link> <download_sha> <binary_name>
#                <extraction_command>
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
#
# Temporary until next Debian release
just_url='https://github.com/casey/just/releases/download/1.58.0'
case "$ARCH" in
  amd64)
    just_sha='4a5cc2f53e6f0f8c59092a6cc38291eb729d46a7dd95d3ae582008881b84931d'
    ;;
  arm64)
    just_sha='748237128c4c40cbdabc65e841d05ceba13cc23a91eaba395495894c1d9764df'
    ;;
esac
install_binary \
  "$just_url/just-1.58.0-$ARCH_TRIPLE-unknown-linux-musl.tar.gz" \
  "$just_sha" \
  'just' \
  'tar -xzf "$archive" -C "$dest"'

# Install BWS
#
# See https://github.com/bitwarden/sdk-sm/releases (use 'bws CLI')
bws_url='https://github.com/bitwarden/sdk-sm/releases/download/bws-v2.1.0'
case "$ARCH" in
  amd64)
    bws_sha='ba8233c3a4aee5d43e3c73bbd04d99e9bc5aba13bbbfd06d89b073abe732b860'
    ;;
  arm64)
    bws_sha='18253757286e119d450133a87eb463bf8c1ce418ce24c834f4f250d60cba6f9e'
    ;;
esac
install_binary \
  "$bws_url/bws-$ARCH_TRIPLE-unknown-linux-gnu-2.1.0.zip" \
  "$bws_sha" \
  'bws' \
  'unzip -qq "$archive" -d "$dest"'

# Install Proton Pass CLI
#
# See https://github.com/protonpass/pass-cli/releases
pass_url='https://github.com/protonpass/pass-cli/releases/download/2.7.1'
case "$ARCH" in
  amd64)
    pass_sha='3e9520fe79ab4698e03905c8bf0fff4889b3028975e832a5f801a9c82008b612'
    ;;
  arm64)
    pass_sha='43616b8c38b44dae702679b376726889a1f9dc767cf86932b29b03d89a93b283'
    ;;
esac
install_binary \
  "$pass_url/pass-cli-linux-$ARCH_TRIPLE" \
  "$pass_sha" \
  'pass-cli' \
  'mv "$archive" "$dest"'

echo "Done."
echo ""

# ------------------------------------------------------------------------------
# LoginD
# ------------------------------------------------------------------------------

systemctl unmask systemd-logind
systemctl start systemd-logind

# ------------------------------------------------------------------------------
# Repository installation
# ------------------------------------------------------------------------------

echo "Starting repository installation..."

rsync -a "$CLONE"/src/ /

# 'just update' compares against this commit
mkdir -p /var/lib/podman-starter
git -C "$CLONE" rev-parse HEAD >/var/lib/podman-starter/commit

rm -rf "$CLONE"
trap - 0 HUP INT TERM

echo "Done."
echo ""

# ------------------------------------------------------------------------------
# File writes
# ------------------------------------------------------------------------------

echo "Starting file writes..."

# SSH configuration, installed from src/etc/ssh/
sshd -t

# Recovery user
#
# Root via sudo, with a copy of root's authorized keys and its own sshd on port
# 2223 (ssh-recovery.service), so a broken root login or SSH configuration does
# not lock the admin out. The home is outside /home/ so 'just userdel' refuses
# to delete it.
if ! getent passwd recovery >/dev/null; then
  useradd --system --user-group --create-home --home-dir /var/lib/recovery \
    --shell /bin/bash --comment 'Recovery user' recovery
fi

# Copied only once, so a rerun never replaces them with broken root keys
recovery_ssh="$(getent passwd recovery | cut -d: -f6)/.ssh"
if [ ! -e "$recovery_ssh/authorized_keys" ]; then
  if [ -s /root/.ssh/authorized_keys ]; then
    install -d -m 0700 -o recovery -g recovery "$recovery_ssh"
    install -m 0600 -o recovery -g recovery \
      /root/.ssh/authorized_keys "$recovery_ssh/authorized_keys"
  else
    echo "Warning: /root/.ssh/authorized_keys is missing or empty," \
      "so the recovery user cannot log in." >&2
  fi
fi

echo 'recovery ALL=(ALL:ALL) NOPASSWD: ALL' >/etc/sudoers.d/recovery
chmod 0440 /etc/sudoers.d/recovery
visudo -c -q -f /etc/sudoers.d/recovery

if [ ! -e /etc/ssh/recovery/ssh_host_ed25519_key ]; then
  ssh-keygen -q -t ed25519 -N '' -C recovery \
    -f /etc/ssh/recovery/ssh_host_ed25519_key
fi
sshd -t -f /etc/ssh/recovery/sshd_config
systemctl enable ssh-recovery.service

# nftables
cat >/etc/nftables.conf <<'EOF'
include "/etc/nftables/podman.nft"
EOF
systemctl enable nftables.service

# Unattended upgrades
#
# Some images, like DietPi, mask the apt timers.
systemctl unmask \
  apt-daily.timer apt-daily-upgrade.timer \
  apt-daily.service apt-daily-upgrade.service
systemctl enable \
  unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer
eval "$(apt-config shell PERIODIC_ENABLE APT::Periodic::Enable)"
if [ "${PERIODIC_ENABLE:-1}" = "0" ]; then
  echo "Warning: APT::Periodic::Enable is 0," \
    "so no automatic updates will run." >&2
  echo "Find the file setting it with" \
    "'grep -r Periodic::Enable /etc/apt/apt.conf.d/'." >&2
fi

# Weekly rebuild of locally built images ('.build' quadlets), for every user
systemctl --global enable podman-rebuild.timer

# ULA generation
mkdir -p /etc/environment.d
basenc -w 0 --base16 </dev/urandom |
  head -c 10 |
  tr '[:upper:]' '[:lower:]' |
  sed -E 's/(.{2})(.{4})(.{4})/ULA=fd\1:\2:\3/' \
    >/etc/environment.d/10-podman-ula.conf

# Git
git config --system init.defaultBranch main

# Hide PIDs
if ! grep -q 'hidepid' /etc/fstab; then
  echo 'proc /proc proc defaults,hidepid=invisible,gid=proc 0 0' >> /etc/fstab
  groupadd -f -r proc
  mount -o remount,hidepid=invisible,gid=proc /proc
fi

# iptables removal
if dpkg-query -W -f='${Status}' iptables 2>/dev/null |
  grep -q 'install ok installed'; then
  removals="$(apt-get -s purge iptables 2>/dev/null |
    sed -n 's/^Remv \([^ ]*\).*/\1/p')"
  unexpected="$(echo "$removals" |
    grep -vxE 'iptables|iptables-persistent|netfilter-persistent' || true)"

  if [ -z "$unexpected" ]; then
    apt-get purge -y -qq iptables
  else
    echo "Warning: leaving iptables installed, other packages need it:" >&2
    echo "$unexpected" >&2
  fi
fi

# Kernel modules
if command -v update-initramfs >/dev/null 2>&1; then
  update-initramfs -u -k all ||
    echo "Warning: could not rebuild the initramfs." >&2
fi
systemctl daemon-reload

# Memory cgroup
if ! grep -qw 'memory' /sys/fs/cgroup/cgroup.controllers 2>/dev/null; then
  echo "Warning: the memory cgroup controller is disabled," \
    "so MemoryMax= in the quadlets has no effect." >&2
  echo "Add 'cgroup_enable=memory' to the kernel command line" \
    "(on a Raspberry Pi: /boot/firmware/cmdline.txt)." >&2
fi

echo "Done."
echo ""

# ------------------------------------------------------------------------------
# Reboot
# ------------------------------------------------------------------------------

REBOOT="${REBOOT:-true}"
if [ "$REBOOT" = "true" ]; then
  echo "Rebooting in one minute..."
  shutdown -r +1
fi
