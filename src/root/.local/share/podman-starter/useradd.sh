#!/usr/bin/env bash
#
# useradd.sh <username> <template> <branch> <id> <subidrange>: add a new user
# to the system and set them up for use with podman. Empty arguments are unset.
# Run by 'just useradd', which validates the formats of id and subidrange.

set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

username="$1"
template="$2"
branch="$3"
id="$4"
subidrange="$5"

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

# check_id <id>: fail if the UID or GID is taken
check_id() {
    [[ -n "$1" ]] || return 0
    if getent passwd "$1" >/dev/null || getent group "$1" >/dev/null; then
        echo "UID or GID '$1' is already in use." >&2
        return 1
    fi
}

# check_subidrange <first-last>: fail if the range is reversed or overlaps
# with an entry in /etc/subuid or /etc/subgid
check_subidrange() {
    local first last file overlap

    [[ -n "$1" ]] || return 0
    first="${1%-*}"
    last="${1#*-}"
    if (( first > last )); then
        echo "Subid range '$1' ends before it starts." >&2
        return 1
    fi
    for file in /etc/subuid /etc/subgid; do
        [[ -f "$file" ]] || continue
        overlap="$(awk -F: -v first="$first" -v last="$last" '
            $2 <= last && $2 + $3 - 1 >= first { print $1 ":" $2 ":" $3 }
        ' "$file")"
        if [[ -n "$overlap" ]]; then
            echo "Subid range '$1' overlaps" \
                "with these entries in $file:" >&2
            echo "$overlap" >&2
            return 1
        fi
    done
}

# Print the lowest free range of SUB_UID_COUNT IDs in /etc/subuid and subgid
next_subidrange() {
    local min max count

    read -r min max count < <(awk '
        $1 == "SUB_UID_MIN" { min = $2 }
        $1 == "SUB_UID_MAX" { max = $2 }
        $1 == "SUB_UID_COUNT" { count = $2 }
        END {
            print (min ? min : 100000), (max ? max : 600100000),
                (count ? count : 65536)
        }
    ' /etc/login.defs)

    { cat /etc/subuid /etc/subgid 2>/dev/null || true; } \
        | awk -F: 'NF >= 3 { print $2, $2 + $3 - 1 }' \
        | sort -n \
        | awk -v first="$min" -v max="$max" -v count="$count" '
            $2 < first { next }
            $1 > first + count - 1 { exit }
            { first = $2 + 1 }
            END {
                if (first + count - 1 > max) {
                    print "No free range of " count \
                        " subordinate IDs below " max "." > "/dev/stderr"
                    exit 1
                }
                print first "-" (first + count - 1)
            }
        '
}

# clone_template <username> <url> <ref>: check out the template into the
# user's home
clone_template() {
    check_user "$1" || return

    # shellcheck disable=SC2016 # Expanded by the inner bash
    runuser -u "$1" -- env \
        HOME="$(getent passwd "$1" | cut -d: -f6)" \
        TEMPLATE_URL="$2" \
        TEMPLATE_REF="${3:-HEAD}" \
        bash -euo pipefail -c '
            umask 077
            cd "$HOME"
            git init -q .
            git remote add origin "$TEMPLATE_URL"
            git fetch -q --depth 1 origin "$TEMPLATE_REF"
            git checkout -f -B main FETCH_HEAD
        '
}

# enable_timer <username>: wait for the user manager, then enable the podman
# auto update timer in it
enable_timer() {
    local uid
    uid="$(id -u "$1")"

    for _ in $(seq 50); do
        [ -S "/run/user/$uid/bus" ] && break
        sleep 0.1
    done
    [ -S "/run/user/$uid/bus" ] || {
        echo "User manager for '$1' did not start." >&2
        return 1
    }

    # shellcheck disable=SC2016 # Expanded by the inner bash
    runuser -u "$1" -- env \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        systemctl --user enable --now podman-auto-update.timer >/dev/null
}

# ------------------------------------------------------------------------------
# User creation
# ------------------------------------------------------------------------------

check_id "$id"
check_subidrange "$subidrange"

if [[ -n "$branch" && -z "$template" ]]; then
    echo "--branch requires --template." >&2
    exit 1
fi

if [[ -z "$subidrange" ]]; then
    subidrange="$(next_subidrange)"
fi

opts=(-m -s '/bin/bash' -K HOME_MODE=0700
    -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0)
if [[ -n "$template" ]]; then
    opts+=(-k '/etc/skel')
else
    opts+=(-k '/etc/skel.d/podman-starter/')
fi
if [[ -n "$id" ]]; then
    groupadd -g "$id" "$username"
    opts+=(-u "$id" -g "$id")
fi

if ! useradd "${opts[@]}" "$username"; then
    [[ -z "$id" ]] || groupdel "$username"
    exit 1
fi

usermod --add-subuids "$subidrange" --add-subgids "$subidrange" "$username"

# Clone before the user manager starts so that it picks up the quadlets
if [[ -n "$template" ]] &&
    ! clone_template "$username" "$template" "$branch"; then
    echo "Cloning the template failed, removing '$username' again." >&2
    userdel -r "$username" 2>/dev/null ||
        echo "Could not remove '$username'." >&2
    exit 1
fi

loginctl enable-linger "$username"
enable_timer "$username"
