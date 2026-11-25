# shellcheck shell=bash
# Functions shared by useradd.sh and userdel.sh.

# check_user <username>: fail unless the user exists, is not root and has its
# home under /home/
check_user() {
    local username="$1" user_home

    getent passwd "$username" >/dev/null || {
        echo "User '$username' does not exist." >&2
        return 1
    }
    user_home="$(getent passwd "$username" | cut -d: -f6)"
    case "$user_home" in
        /home/?*) ;;
        *)
            echo "Refusing to operate on '$username'" \
                "with home directory '$user_home'." >&2
            return 1
            ;;
    esac
    if [[ "$(id -u "$username")" -eq 0 ]]; then
        echo "Refusing to operate on '$username' with UID 0." >&2
        return 1
    fi
}
