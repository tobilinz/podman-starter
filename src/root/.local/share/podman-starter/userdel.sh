#!/usr/bin/env bash
#
# userdel.sh <username>: remove an existing user from the system and delete all
# their files. Run by 'just userdel'.

set -euo pipefail

# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

username="$1"

# stop_user <username>: stop all services, containers, sessions and other
# processes of the user
stop_user() {
    local uid
    uid="$(id -u "$1")"

    loginctl disable-linger "$1"
    systemctl stop "user@$uid.service"
    loginctl terminate-user "$1" 2>/dev/null || true

    for _ in $(seq 50); do
        pgrep -u "$uid" >/dev/null || break
        sleep 0.1
    done
    if pgrep -u "$uid" >/dev/null; then
        pkill -KILL -u "$uid" || true
        sleep 1
    fi
}

check_user "$username"
stop_user "$username"
userdel -r "$username"
