#!/usr/bin/env bash
#
# snapshot.sh [<output>] [<files>]: print a read-only Markdown snapshot of this
# server: versions, containers, pending updates and security-relevant settings,
# for a security review (e.g. by an AI assistant or a person). It changes
# nothing. <files> 'no' leaves out the files of each user's last commit.

set -uo pipefail

output="${1:-}"
files="${2:-yes}"
if [[ "$files" != yes && "$files" != no ]]; then
    echo "<files> must be 'yes' or 'no', not '$files'." >&2
    exit 1
fi

# Limits for the committed files
max_file_bytes=65536
max_total_bytes=524288
max_files=300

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
    "$@" 2>&1 | sed -e 's/```/` ` `/g' -e '$a\'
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

# looks_secret <path>: true if a file name suggests a secret
looks_secret() {
    local name="${1##*/}"
    name="${name,,}"
    case "$name" in
        .env.* | *secret* | *-vars | *.key | *.pem | *.p12 | *.pfx | *.kdbx | \
            *.age | id_* | *token* | *password* | *passwd* | *credential* | \
            .netrc | privatekey)
            return 0 ;;
    esac
    return 1
}

# content_secret <file>: true if the file contains something that looks like a
# secret.
# Quadlet 'Secret=' lines only reference podman secrets by name and are skipped.
# No 'grep -q': with pipefail, its early exit would make the first grep fail
# with SIGPIPE on large files and the check report "no secret".
content_secret() {
    grep -vaiE '^[[:space:]]*#?[[:space:]]*Secret[[:space:]]*=' "$1" |
        grep -aiE >/dev/null \
        -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
        -e '(api[_-]?key|secret|token|passw(or)?d|private[_-]?key)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"']?[^[:space:]"'"'"'${<][^[:space:]"'"'"']{5,}' \
        -e 'ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9_-]{20,}'
}

# fence: print stdin as a Markdown code block
fence() {
    printf '```\n'
    # '$a\' ends a last line that has no newline, so the fence stays closed
    sed -e 's/```/` ` `/g' -e '$a\'
    printf '```\n'
}

# git_report <user> <home>: status and committed files of the user's home repo
git_report() {
    local user="$1" home="$2" g entry meta path mode type obj size nul blob \
        total=0 count=0
    g=(as_user "$user" git -C "$home")

    printf '\n#### Git\n\n'
    if [[ ! -e "$home/.git" ]]; then
        printf 'The home is not a git repository: its configuration is not version-controlled.\n'
        return
    fi
    # Remote URLs without any credentials in them
    printf -- '- Remotes: %s\n' "$("${g[@]}" remote -v 2>/dev/null |
        awk '$3 == "(fetch)" { print $1 " " $2 }' |
        sed -E 's#://[^/@]+@#://#' | tr '\n' ' ')"
    printf -- '- Last commit: %s\n' \
        "$("${g[@]}" log -1 --format='%h %ci %s' 2>/dev/null || echo none)"
    printf '\nStatus (names only; uncommitted contents are never included):\n'
    block "${g[@]}" status --porcelain=v1 --branch --untracked-files=all

    [[ "$files" == no ]] && return
    "${g[@]}" rev-parse -q --verify HEAD >/dev/null 2>&1 || return

    printf '\nFiles of the last commit (from HEAD, not from the working tree):\n'
    blob="$(mktemp)"
    while IFS= read -r -d '' entry; do
        meta="${entry%%$'\t'*}"
        path="${entry#*$'\t'}"
        read -r mode type obj <<<"$meta"
        [[ "$type" == blob ]] || continue
        if (( count >= max_files || total >= max_total_bytes )); then
            printf '\n(Limit reached, the remaining files are left out.)\n'
            break
        fi
        printf '\n`%s`' "$path"
        if [[ "$mode" == 120000 ]]; then
            printf ' → symlink to `%s`\n' "$("${g[@]}" cat-file blob "$obj")"
            continue
        fi
        if looks_secret "$path" && [[ "$path" != .config/containers/secrets ]]; then
            printf ': **left out, the name looks like a secret, but it is committed.**\n'
            continue
        fi
        size="$("${g[@]}" cat-file -s "$obj")"
        if (( size > max_file_bytes )); then
            printf ': left out, %s bytes\n' "$size"
            continue
        fi
        "${g[@]}" cat-file blob "$obj" >"$blob"
        nul="$(tr -cd '\000' <"$blob" | wc -c)"
        if (( nul > 0 )); then
            printf ': left out, binary\n'
            continue
        fi
        case "${path##*/}" in
            env | *.env)
                # Variable names only, also of commented-out assignments.
                # Other lines (continued or multi-line values) are left out.
                printf ' (values left out):\n'
                sed -E \
                    -e 's/^([[:space:]]*#?[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\1=…/' \
                    -e t \
                    -e '/^[[:space:]]*(#|$)/! s/.*/…/' \
                    "$blob" | fence
                ;;
            secrets)
                # Generator types only: 'random N' and 'manual' are kept,
                # commands (which could contain a value) are left out, also in
                # comments. Other lines are left out.
                printf ' (commands left out):\n'
                sed -E \
                    -e '/^[^=#]+=(random([[:space:]]+[0-9]+)?|manual)[[:space:]]*$/b' \
                    -e 's/^([[:space:]]*#?[^=#]+)=.*/\1=<command>/' \
                    -e t \
                    -e '/^[[:space:]]*(#|$)/! s/.*/…/' \
                    "$blob" | fence
                ;;
            *)
                if content_secret "$blob"; then
                    printf ': **left out, the content looks like a secret, but it is committed.**\n'
                    continue
                fi
                printf '\n'
                fence <"$blob"
                ;;
        esac
        total=$(( total + size ))
        count=$(( count + 1 ))
    done < <("${g[@]}" ls-tree -r -z --full-tree HEAD 2>/dev/null)
    rm -f "$blob"
}

# ------------------------------------------------------------------------------

printf '# Snapshot: %s\n\n' "$(hostname -f 2>/dev/null || hostname)"
printf -- '- Taken: %s\n' "$(date -u '+%Y-%m-%d %H:%M UTC')"
printf -- '- Script: podman-starter snapshot.sh v3\n'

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
printf -- '- Kernel modules frozen: %s\n' \
    "$(cat /proc/sys/kernel/modules_disabled 2>/dev/null)"
printf -- '- Memory cgroup controller: %s\n' \
    "$(grep -qw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null && echo yes || echo NO)"

section 'podman-starter'
printf -- '- Installed commit: %s\n' \
    "$(tr -d '[:space:]' </var/lib/podman-starter/commit 2>/dev/null || echo 'missing')"
# Files 'just update' was told to skip, as "<mode> <blob> <path>" with the
# repo's version that was skipped. "on disk" says whether the file now matches
# that version, so local changes are visible.
if [[ -s /var/lib/podman-starter/skipped ]]; then
    printf -- '- Skipped files (repo blob that was skipped → state on disk):\n\n'
    printf '```\n'
    while read -r mode blob path; do
        # From / and without filters, so no repository around the current
        # directory changes the hash or runs its filters as root
        if [[ ! -e "$path" ]]; then
            state='missing'
        elif ! local_blob="$(cd / && git hash-object --no-filters -- "$path" 2>/dev/null)"; then
            state='unreadable'
        elif [[ "$local_blob" == "$blob" ]]; then
            state='same as the skipped repo version'
        else
            state="local version ${local_blob:0:12}"
        fi
        printf '%s %s %s → %s\n' "$mode" "${blob:0:12}" "$path" "$state"
    done </var/lib/podman-starter/skipped
    printf '```\n'
else
    printf -- '- Skipped files: none\n'
fi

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
block sh -c "sshd -T -f /etc/ssh/recovery/sshd_config 2>/dev/null | grep -E '^(port|allowusers|permitrootlogin|passwordauthentication|maxauthtries|kexalgorithms) '"
printf 'OpenSSH version:\n'
block sh -c "ssh -V 2>&1"
printf 'Drop-ins in /etc/ssh/sshd_config.d (read in this order, first value wins):\n'
block ls -1 /etc/ssh/sshd_config.d
printf 'Authorized keys (fingerprints and comments only):\n'
printf '```\n'
while IFS=: read -r name _ uid _ _ dir _; do
    for f in "$dir/.ssh/authorized_keys" "$dir/.ssh/authorized_keys2"; do
        [[ -s "$f" ]] || continue
        printf '%s (%s):\n' "$name" "${f#"$dir"/}"
        ssh-keygen -lf "$f" 2>&1 | sed 's/^/  /'
    done
done < <(getent passwd)
printf '```\n'

section 'SSH logins in the last 7 days'
# Counts only, no addresses
printf '```\n'
journalctl -q -u ssh -u ssh-recovery --since '-7 days' -o cat 2>/dev/null |
    sed -nE 's/^(Accepted [a-z-]+ for [^ ]+) from .*/\1/p
        s/^(Failed [a-z-]+ for) (invalid user )?[^ ]+ from .*/\1 \2.../p
        s/^Invalid user .*/Invalid user .../p' |
    sort | uniq -c | sort -rn
printf '```\n'

section 'Listening sockets'
block ss -Htulnp

section 'Firewall (nftables)'
printf -- '- nftables.service: %s, %s\n' \
    "$(systemctl is-enabled nftables 2>&1)" "$(systemctl is-active nftables 2>&1)"
if nft_check="$(nft -c -f /etc/nftables.conf 2>&1)"; then
    printf -- '- Config check (nft -c -f /etc/nftables.conf): ok\n'
else
    printf -- '- **Config check (nft -c -f /etc/nftables.conf): failed**\n'
    block printf '%s\n' "$nft_check"
fi
printf -- '- iptables installed: %s\n' "$(have iptables && echo yes || echo no)"
printf '\nConfiguration files:\n'
block find /etc/nftables.conf /etc/nftables -type f -printf '%M %u %p\n'
printf 'Loaded ruleset:\n'
block nft list ruleset

section 'Failed units'
block systemctl --failed --no-legend

section 'Timers'
block systemctl list-timers --all --no-legend --no-pager

section 'Accounts'
printf 'Users with a login shell (name, UID, shell, password status):\n'
printf '```\n'
while IFS=: read -r name _ uid _ _ _ shell; do
    case "$shell" in */nologin | */false | */sync | '') continue ;; esac
    # passwd -S: P = password set, L = locked, NP = no password
    printf '%-16s %6s  %-18s %s\n' "$name" "$uid" "$shell" \
        "$(passwd -S "$name" 2>/dev/null | awk '{ print $2 }')"
done < <(getent passwd)
printf '```\n'
printf 'sudo group: %s\n\n' "$(getent group sudo | cut -d: -f4)"
printf 'Rules in /etc/sudoers.d (comments left out):\n'
printf '```\n'
for f in /etc/sudoers.d/*; do
    [[ -f "$f" ]] || continue
    printf '%s:\n' "$f"
    grep -vE '^[[:space:]]*(#|$)' "$f" | sed 's/^/  /'
done
printf '```\n'

section 'Kernel hardening'
block sysctl -e \
    kernel.kptr_restrict kernel.dmesg_restrict kernel.yama.ptrace_scope \
    kernel.unprivileged_bpf_disabled net.core.bpf_jit_harden kernel.sysrq \
    kernel.unprivileged_userns_clone user.max_user_namespaces fs.suid_dumpable \
    fs.protected_symlinks fs.protected_hardlinks fs.protected_fifos \
    fs.protected_regular net.ipv4.ip_forward net.ipv6.conf.all.forwarding \
    net.ipv4.conf.all.rp_filter net.ipv4.conf.all.accept_redirects \
    net.ipv6.conf.all.accept_redirects net.ipv4.conf.all.send_redirects \
    net.ipv4.conf.all.accept_source_route net.ipv4.tcp_syncookies \
    net.ipv4.ip_unprivileged_port_start
printf 'Loaded kernel modules:\n'
block sh -c "cut -d' ' -f1 /proc/modules | sort | tr '\n' ' '; echo"

section 'Processes still using replaced files'
# After an update, a process keeps the old library or binary until it
# restarts. These need a restart (or a reboot) to get the fix.
printf '```\n'
for maps in /proc/[0-9]*/maps; do
    pid="${maps#/proc/}"
    pid="${pid%/maps}"
    grep -qE '/(usr/)?(lib|lib64|bin|sbin|libexec)/[^ ]* \(deleted\)$' "$maps" 2>/dev/null || continue
    printf '%s %s\n' "$(cat "/proc/$pid/comm" 2>/dev/null)" \
        "$(grep -oE '[^/]+\.(service|scope)' "/proc/$pid/cgroup" 2>/dev/null | tail -n 1)"
done | sort | uniq -c
printf '```\n'

section 'Setuid and setgid files'
# Leaves out the users' container storage (image layers, not usable as root)
block find / -xdev -path '*/.local/share/containers' -prune -o \
    -type f \( -perm -4000 -o -perm -2000 \) -printf '%M %u:%g %p\n'

section 'Disk and time'
block df -hT -x tmpfs -x devtmpfs -x overlay -x squashfs -x efivarfs
block timedatectl show -p Timezone -p NTP -p NTPSynchronized

mapfile -t users < <(ls /var/lib/systemd/linger 2>/dev/null)

# wg_report <wg command...>: interfaces, peer counts and listen ports, and per
# peer the address family and port of its endpoint and the age of the last
# handshake. Keys and endpoint addresses are left out.
wg_report() {
    local i n peer endpoint port family when now
    now="$(date +%s)"
    for i in $("$@" show interfaces 2>/dev/null); do
        printf '%s: %s peers, listen port %s\n' "$i" \
            "$("$@" show "$i" peers 2>/dev/null | wc -l)" \
            "$("$@" show "$i" listen-port 2>/dev/null)"
        n=0
        while read -r peer endpoint; do
            n=$((n + 1))
            case "$endpoint" in
                '(none)'|'') family=none port=- ;;
                \[*) family=IPv6 port="${endpoint##*:}" ;;
                *) family=IPv4 port="${endpoint##*:}" ;;
            esac
            when="$("$@" show "$i" latest-handshakes 2>/dev/null |
                awk -v p="$peer" '$1 == p { print $2 }')"
            if [[ "$when" =~ ^[1-9][0-9]*$ ]]; then
                when="$((now - when)) s ago"
            else
                when=never
            fi
            printf '  peer %s: endpoint %s port %s, last handshake %s\n' \
                "$n" "$family" "$port" "$when"
        done < <("$@" show "$i" endpoints 2>/dev/null)
    done
}

# wg_path_mtu: for each host WireGuard peer endpoint, the path MTU the kernel
# has learned for it (shown by "ip route get" only after a "packet too big").
# The address itself is left out.
wg_path_mtu() {
    local i peer endpoint addr mtu
    for i in $(wg show interfaces 2>/dev/null); do
        while read -r peer endpoint; do
            [[ "$endpoint" == '(none)' || -z "$endpoint" ]] && continue
            addr="${endpoint%:*}"
            addr="${addr#[}"
            addr="${addr%]}"
            mtu="$(ip route get "$addr" 2>/dev/null | grep -o 'mtu [0-9]*')"
            printf '%s: route to endpoint %s\n' "$i" "${mtu:-has no learned MTU}"
        done < <(wg show "$i" endpoints 2>/dev/null)
    done
}

section 'WireGuard'
printf -- '- Module loaded on host: %s\n\n' \
    "$(grep -q '^wireguard ' /proc/modules 2>/dev/null && echo yes || echo no)"
printf 'Host interfaces (keys and endpoint addresses left out):\n'
if have wg; then
    block sh -c 'ip -o link show type wireguard | awk "{ print \$2, \$4, \$5 }"'
    block wg_report wg
    block wg_path_mtu
else
    printf 'wg not installed on the host.\n\n'
fi
# A main server runs its tunnel in a container. Only containers with a
# WireGuard interface in their network namespace are asked, with their own wg.
printf 'Container interfaces (keys and endpoint addresses left out):\n'
if have nsenter && have ip; then
    printf '```\n'
    found=0
    for u in "${users[@]}"; do
        getent passwd "$u" >/dev/null || continue
        for c in $(as_user "$u" podman ps -q 2>/dev/null); do
            read -r pid name < <(as_user "$u" podman inspect \
                --format '{{.State.Pid}} {{.Name}}' "$c" 2>/dev/null) ||
                continue
            [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
            # Joins only the network namespace, so this is the host's ip
            links="$(nsenter -t "$pid" -n ip -o link show type wireguard 2>/dev/null)"
            [[ -n "$links" ]] || continue
            found=1
            printf '%s/%s:\n' "$u" "$name"
            awk '{ print "  " $2, $4, $5 }' <<<"$links"
            report="$(wg_report as_user "$u" podman exec "$c" wg)"
            printf '%s\n' "${report:-WireGuard interface found, but wg failed in the container}" |
                sed -e 's/```/` ` `/g' -e 's/^/  /'
        done
    done
    (( found )) || printf 'none\n'
    printf '```\n'
else
    printf 'nsenter or ip not installed on the host.\n'
fi

section 'Users running containers'
if (( ${#users[@]} == 0 )); then
    echo 'No lingering users.'
fi
for u in "${users[@]}"; do
    getent passwd "$u" >/dev/null || continue
    printf '\n### User: %s\n\n' "$u"
    home="$(getent passwd "$u" | cut -d: -f6)"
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
    printf 'Container security settings (no environment, no commands):\n'
    printf '```\n'
    for c in $(as_user "$u" podman ps -aq 2>/dev/null); do
        as_user "$u" podman inspect --format \
            '{{.Name}}: user={{.Config.User}} privileged={{.HostConfig.Privileged}} readonly={{.HostConfig.ReadonlyRootfs}} caps={{.EffectiveCaps}} secopt={{.HostConfig.SecurityOpt}} net={{.HostConfig.NetworkMode}} ports={{.HostConfig.PortBindings}} memory={{.HostConfig.Memory}} pids={{.HostConfig.PidsLimit}} mounts={{range .Mounts}}{{.Type}}:{{.Source}}->{{.Destination}}{{if not .RW}}(ro){{end}} {{end}}' \
            "$c" 2>&1
    done
    printf '```\n'
    printf 'User timers:\n'
    block as_user "$u" systemctl --user list-timers --all --no-legend --no-pager
    printf 'Failed user units:\n'
    block as_user "$u" systemctl --user --failed --no-legend

    git_report "$u" "$home"
done

section 'Podman'
block podman --version
