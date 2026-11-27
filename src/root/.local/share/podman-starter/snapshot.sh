#!/usr/bin/env bash
#
# snapshot.sh [<output>]: print a read-only Markdown snapshot of this server:
# versions, containers, pending updates and security-relevant settings, for a
# security review (e.g. by an AI assistant or a person). It changes nothing.

set -uo pipefail

output="${1:-}"

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Run as root (needed to see every user's containers)." >&2
    exit 1
fi

if [[ -n "$output" ]]; then
    umask 077
    exec >"$output" || exit 1
    trap 'echo "Snapshot written to $output" >&2' EXIT
fi

have() { command -v "$1" >/dev/null 2>&1; }

section() { printf '\n## %s\n\n' "$1"; }

# block <command...>: run a command and print its output in a code block
block() {
    printf '```\n'
    "$@" 2>&1 | sed 's/```/` ` `/g'
    printf '```\n'
}

# as_user <user> <command...>: run a command in a user's systemd/podman context
as_user() {
    local user="$1" uid
    shift
    uid="$(id -u "$user")"
    runuser -u "$user" -- env \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        HOME="$(getent passwd "$user" | cut -d: -f6)" \
        "$@"
}

# ------------------------------------------------------------------------------

printf '# Snapshot: %s\n\n' "$(hostname -f 2>/dev/null || hostname)"
printf -- '- Taken: %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')"
printf -- '- Script: podman-starter snapshot.sh v1\n'

section 'System'
. /etc/os-release
printf -- '- OS: %s\n' "${PRETTY_NAME:-unknown}"
printf -- '- Debian version: %s\n' "$(cat /etc/debian_version 2>/dev/null)"
printf -- '- Architecture: %s\n' "$(dpkg --print-architecture)"
printf -- '- Running kernel: %s\n' "$(uname -r)"
printf -- '- Uptime since: %s\n' "$(uptime -s)"
if [[ -f /var/run/reboot-required ]]; then
    printf -- '- **Reboot required** for: %s\n' \
        "$(tr '\n' ' ' </var/run/reboot-required.pkgs 2>/dev/null)"
else
    printf -- '- Reboot required: no\n'
fi
printf -- '- podman-starter commit: %s\n' \
    "$(cat /var/lib/podman-starter/commit 2>/dev/null || echo 'missing')"
printf -- '- Kernel modules frozen: %s\n' \
    "$(cat /proc/sys/kernel/modules_disabled 2>/dev/null)"
printf -- '- Memory cgroup controller: %s\n' \
    "$(grep -qw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null && echo yes || echo NO)"

section 'Installed kernels'
block dpkg-query -W -f='${Package} ${Version}\n' 'linux-image-*'

section 'Watched packages'
# Packages from podman-starter's packages.txt and their dependencies that
# matter for security. Packages that are not installed are left out.
pkgs=(
    podman passt uidmap aardvark-dns netavark conmon crun runc
    containers-common golang-github-containers-common
    openssh-server openssh-client systemd sudo nftables
    unattended-upgrades git rsync wget python3 libc6 openssl libssl3 libssl3t64
    wireguard wireguard-tools restic rclone dbus
)
printf '```\n'
for p in "${pkgs[@]}"; do
    v="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)"
    s="$(dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null)"
    if [[ "$s" == ii* ]]; then
        printf '%-32s %s\n' "$p" "$v"
    fi
done
printf '```\n'

section 'Pending apt upgrades'
block sh -c 'apt list --upgradable -qq 2>/dev/null'

section 'Unattended upgrades: last runs'
if [[ -r /var/log/unattended-upgrades/unattended-upgrades.log ]]; then
    block tail -n 15 /var/log/unattended-upgrades/unattended-upgrades.log
else
    echo 'No log found.'
fi

section 'Binaries installed by init.sh'
printf '```\n'
for b in just bws pass-cli restic rclone; do
    if have "$b"; then
        printf '%-10s %s (%s)\n' "$b" \
            "$("$b" --version 2>/dev/null | head -n 1)" "$(command -v "$b")"
    fi
done
printf '```\n'

section 'SSH (effective settings)'
block sh -c "sshd -T 2>/dev/null | grep -E '^(port|permitrootlogin|passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|maxauthtries|x11forwarding|allowagentforwarding|allowtcpforwarding|ciphers|macs|kexalgorithms) '"
printf 'Recovery sshd:\n'
block sh -c "sshd -T -f /etc/ssh/recovery/sshd_config 2>/dev/null | grep -E '^(port|allowusers|permitrootlogin|passwordauthentication|maxauthtries) '"
printf 'OpenSSH version:\n'
block sh -c "ssh -V 2>&1"

section 'Listening sockets'
block ss -Htulnp

section 'nftables tables'
block nft list tables

section 'Failed units'
block systemctl --failed --no-legend

section 'WireGuard'
if have wg; then
    printf 'Interfaces and peer counts (keys and endpoints left out):\n'
    printf '```\n'
    for i in $(wg show interfaces 2>/dev/null); do
        printf '%s: %s peers, listen port %s\n' "$i" \
            "$(wg show "$i" peers | wc -l)" "$(wg show "$i" listen-port)"
    done
    printf '```\n'
else
    echo 'wg not installed on the host.'
fi
printf 'Module loaded on host: %s\n' \
    "$(grep -q '^wireguard ' /proc/modules 2>/dev/null && echo yes || echo no)"

section 'Users running containers'
mapfile -t users < <(ls /var/lib/systemd/linger 2>/dev/null)
if (( ${#users[@]} == 0 )); then
    echo 'No lingering users.'
fi
for u in "${users[@]}"; do
    getent passwd "$u" >/dev/null || continue
    printf '\n### User: %s\n\n' "$u"
    home="$(getent passwd "$u" | cut -d: -f6)"
    if [[ -d "$home/.git" ]]; then
        printf -- '- Template repo: %s @ %s\n' \
            "$(as_user "$u" git -C "$home" remote get-url origin 2>/dev/null || echo none)" \
            "$(as_user "$u" git -C "$home" rev-parse --short HEAD 2>/dev/null)"
    fi
    printf -- '- Quadlet files: %s\n' \
        "$(ls "$home/.config/containers/systemd" 2>/dev/null | tr '\n' ' ')"
    printf '\nContainers (image, image ID, created, state):\n'
    block as_user "$u" podman ps -a \
        --format '{{.Names}}  {{.Image}}  {{.ImageID}}  {{.CreatedHuman}}  {{.State}}'
    printf 'Image digests and labelled versions:\n'
    block as_user "$u" podman images --digests \
        --format '{{.Repository}}:{{.Tag}}  {{.Digest}}  {{.Created}}'
    printf 'Auto-update dry run:\n'
    block as_user "$u" podman auto-update --dry-run \
        --format '{{.Unit}}  {{.Image}}  {{.Policy}}  {{.Updated}}'
    printf 'Failed user units:\n'
    block as_user "$u" systemctl --user --failed --no-legend
done

section 'Podman'
block podman --version
