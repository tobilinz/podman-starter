import 'shared.just'

export ALLOWLIST := '/etc/modules-load.d/podman-starter.conf'
export BLACKLIST := '/etc/modprobe.d/podman-starter-blacklist.conf'
export LOCK_UNIT := 'lock-kernel-modules.service'

this := quote(just_executable()) + " -f " + quote(source_file())

# List all commands
[script]
default:
    {{ this }} --list

    echo ''
    echo "Allowlist: $ALLOWLIST"
    echo "Blacklist: $BLACKLIST"
    echo ''
    echo 'Workflow: boot, start every container, then run "just module audit".'
    echo 'Once the audit is clean, "just module lock" makes it permanent.'

# Compare the loaded modules against the allowlist
[script]
audit:
    set -euo pipefail

    RED='\033[0;31m'
    YELLOW='\033[0;33m'
    GREEN='\033[0;32m'
    NORMAL='\033[0m'

    normalize() { tr '-' '_' | sort -u; }

    loaded="$(lsmod | tail -n +2 | awk '{print $1}' | normalize)"
    # Every modules-load.d file counts, not just ours: systemd-modules-load
    # loads them all at boot, before the freeze. Same precedence as systemd: a
    # name in /etc shadows it in /run, which shadows /usr/lib; a link to
    # /dev/null masks it. Not 'systemd-analyze cat-config', which aborts on a
    # dangling symlink -- Debian ships modules.conf -> ../modules.
    conf_files() {
        local dir file
        local -A seen=()
        for dir in /etc /run /usr/local/lib /usr/lib; do
            for file in "$dir"/modules-load.d/*.conf; do
                [[ -e "$file" ]] || continue
                [[ -v "seen[${file##*/}]" ]] && continue
                seen["${file##*/}"]=1
                [[ "$(readlink -f "$file")" == /dev/null ]] && continue
                echo "$file"
            done
        done
    }
    allowed="$(conf_files | xargs -r -d '\n' cat \
        | grep -vE '^\s*([#;]|$)' | awk '{print $1}' | normalize)"
    # Their dependencies are loaded along with them. -D is a dry run, so it
    # works while loading is frozen.
    deps="$(for mod in $allowed; do
        modprobe -D "$mod" 2>/dev/null || true
    done | awk '$1 == "insmod" {print $2}' \
        | sed 's|.*/||; s|\.ko.*$||' | normalize)"
    builtin_file="/lib/modules/$(uname -r)/modules.builtin"
    if [[ -r "$builtin_file" ]]; then
        builtin="$(sed 's|.*/||; s|\.ko$||' <"$builtin_file" | normalize)"
    else
        # Without it, builtin modules look like they failed to load.
        echo "Note: $builtin_file is unreadable; treating nothing as builtin."
        echo ''
        builtin=''
    fi

    # Loaded, but nothing in this project asked for it.
    unexpected="$(comm -23 <(echo "$loaded") \
        <(printf '%s\n%s\n' "$allowed" "$deps" | normalize))"

    # On the allowlist, but absent from lsmod and not builtin: a typo, or a
    # module this kernel does not have.
    missing="$(comm -13 <(echo "$loaded") <(echo "$allowed") \
        | comm -23 - <(echo "$builtin"))"

    status=0

    if [[ -n "$missing" ]]; then
        echo -e "${RED}Allowlisted but not loaded and not builtin:${NORMAL}"
        echo "$missing" | sed 's/^/  /'
        echo '  -> Check for typos. Locking now would be safe,' \
            'but these entries'
        echo '     are doing nothing.'
        echo ''
        status=1
    fi

    if [[ -n "$unexpected" ]]; then
        echo -e "${YELLOW}Loaded but not on the allowlist:${NORMAL}"
        while IFS= read -r mod; do
            [[ -z "$mod" ]] && continue
            info="$(awk -v m="$mod" '$1 == m {
                printf "refcount %s", $3
                if ($4 != "") printf ", used by %s", $4
            }' < <(lsmod | tr '-' '_'))"
            printf '  %-28s %s\n' "$mod" "${info:-?}"
        done <<<"$unexpected"
        echo ''
        echo '  These are hardware, filesystem and boot modules' \
            'for this specific'
        echo '  machine. Anything here that is genuinely unnecessary belongs in'
        echo "  $BLACKLIST."
        echo '  Anything needed but missing from the allowlist' \
            'must be added to it'
        echo '  (or to any other /etc/modules-load.d/*.conf)' \
            'before locking, or it'
        echo '  will be unavailable after the next reboot.'
        echo ''
    fi

    if [[ -z "$missing" && -z "$unexpected" ]]; then
        echo -e "${GREEN}Loaded module set matches the allowlist" \
            "exactly.${NORMAL}"
        echo ''
    fi

    {{ this }} status
    exit "$status"

# Show modules that are currently loaded but unused by anything
[script]
unused:
    set -euo pipefail

    echo 'Loaded with a reference count of 0 (nothing is using them right now):'
    echo ''
    lsmod | awk 'NR > 1 && $3 == 0 {printf "  %-28s %s\n", $1, $2}'
    echo ''
    echo 'A zero count is a hint, not proof -- a module can be idle now and'
    echo 'needed later. Verify before blacklisting.'

# Report whether module loading is currently frozen
[script]
status:
    set -euo pipefail

    GREEN='\033[0;32m'
    YELLOW='\033[0;33m'
    NORMAL='\033[0m'

    count="$(lsmod | tail -n +2 | wc -l)"

    if [[ "$(sysctl -n kernel.modules_disabled)" == '1' ]]; then
        echo -e "${GREEN}Module loading is frozen${NORMAL}" \
            "($count loaded, no further loads possible)."
    else
        echo -e "${YELLOW}Module loading is open${NORMAL} ($count loaded)."
    fi

    if systemctl is-enabled --quiet "$LOCK_UNIT" 2>/dev/null; then
        echo "$LOCK_UNIT is enabled and will freeze loading on every boot."
    else
        echo "$LOCK_UNIT is not enabled. Run 'just module lock' to enable it."
    fi

# Enable the boot-time freeze, and apply it now
[confirm("This freezes module loading until the next reboot, on every boot from now on. Run 'just module audit' first. Continue? [y/N]")]
[script]
lock:
    set -euo pipefail

    systemctl enable "$LOCK_UNIT"
    systemctl start "$LOCK_UNIT"

    {{ this }} status

# Disable the boot-time freeze. Takes effect on the next reboot
[script]
unlock:
    set -euo pipefail

    systemctl disable "$LOCK_UNIT"

    echo 'Disabled for future boots.'
    echo 'The running kernel stays frozen until you reboot --' \
        'the switch is one-way.'
