#!/usr/bin/env bash
#
# update.sh <repo> <branch>: interactively update system files and packages
# to the latest version of this project. Run by 'just update'.

set -euo pipefail

repo="$1"
branch="$2"

RED='\033[0;31m'
YELLOW='\033[0;33m'
GREEN='\033[0;32m'
BOLD='\033[1m'
DIM='\033[2m'
NORMAL='\033[0m'

commit_file='/var/lib/podman-starter/commit'
# Skipped files as "<mode> <blob> <path>": the repo version that was skipped
skip_file='/var/lib/podman-starter/skipped'

# ------------------------------------------------------------------------------
# Fetch and compare
# ------------------------------------------------------------------------------

umask 022
clone="$(mktemp -d)"
trap 'rm -rf "$clone"' EXIT

git clone -q --branch "$branch" "$repo.git" "$clone"
new="$(git -C "$clone" rev-parse HEAD)"

old=''
if [[ -r "$commit_file" ]]; then
    old="$(tr -d '[:space:]' <"$commit_file")"
fi
if [[ "$old" =~ ^[0-9a-f]{7,64}$ ]] &&
    git -C "$clone" cat-file -e "$old^{commit}" 2>/dev/null; then
    echo -e "Comparing / with $repo ($branch @ ${new:0:7})," \
        "last updated to ${old:0:7}"
else
    echo -e "Comparing / with $repo ($branch @ ${new:0:7})"
    echo -e "${YELLOW}Note: $commit_file holds no commit of this" \
        "repository, so files and packages removed from it are not" \
        "detected.${NORMAL}"
    old=''
fi
echo ''

# The repo version of each file as "<mode> <blob>"
declare -A version=()
while IFS= read -r -d '' entry; do
    meta="${entry%%$'\t'*}"
    rel="${entry#*$'\t'}"
    version["/${rel#src/}"]="${meta%% *} ${meta##* }"
done < <(git -C "$clone" ls-tree -r -z HEAD -- src/)

declare -A skipped=()
if [[ -r "$skip_file" ]]; then
    while read -r mode blob path; do
        if [[ -n "$path" ]]; then
            skipped["$path"]="$mode $blob"
        fi
    done <"$skip_file"
fi

# Files skipped before whose repo version has not changed since are not
# asked about again
declare -A status=()
still_skipped=()
while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    src="$clone/src/$rel"
    if [[ ! -e "/$rel" && ! -L "/$rel" ]]; then
        state=new
    elif ! cmp -s "$src" "/$rel" ||
        [[ "$(stat -c %a "$src")" != "$(stat -c %a "/$rel")" ]]; then
        state=changed
    else
        continue
    fi
    if [[ "${skipped["/$rel"]-}" == "${version["/$rel"]-}" ]]; then
        still_skipped+=("/$rel")
    else
        status["/$rel"]="$state"
    fi
done < <(cd "$clone/src" && find . -type f -print0)
if (( ${#still_skipped[@]} )); then
    mapfile -t still_skipped < <(printf '%s\n' "${still_skipped[@]}" |
        LC_ALL=C sort)
fi

if [[ -n "$old" ]]; then
    while IFS= read -r -d '' rel; do
        rel="${rel#src/}"
        if [[ -e "/$rel" || -L "/$rel" ]]; then
            status["/$rel"]=removed
        fi
    done < <(git -C "$clone" diff -z --no-renames --name-only \
        --diff-filter=D "$old" HEAD -- src/)
fi

paths=()
if (( ${#status[@]} )); then
    mapfile -t paths < <(printf '%s\n' "${!status[@]}" | LC_ALL=C sort)
fi

installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" == \
        *'install ok installed'* ]]
}
# Package names from packages.txt, without comments and blank lines
package_list() {
    sed 's/#.*//; s/[[:space:]]//g' | grep -v '^$' | LC_ALL=C sort -u
}

new_packages=()
while IFS= read -r pkg; do
    installed "$pkg" || new_packages+=("$pkg")
done < <(package_list <"$clone/packages.txt")

dropped_packages=()
if [[ -n "$old" ]]; then
    while IFS= read -r pkg; do
        if installed "$pkg"; then
            dropped_packages+=("$pkg")
        fi
    done < <(LC_ALL=C comm -23 \
        <(git -C "$clone" show "$old:packages.txt" 2>/dev/null |
            package_list) \
        <(package_list <"$clone/packages.txt"))
fi

if (( ${#paths[@]} + ${#new_packages[@]} \
    + ${#dropped_packages[@]} == 0 )) &&
    { [[ -z "$old" ]] ||
        git -C "$clone" diff --quiet "$old" HEAD -- init.sh; }; then
    echo 'Already up to date.'
    if (( ${#still_skipped[@]} )); then
        echo "Skipped files unchanged in the repo since you skipped them:" \
            "${#still_skipped[@]} (see $skip_file)."
    fi
    exit 0
fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

join() {
    local out
    printf -v out '%s, ' "$@"
    echo "${out%, }"
}

# ask <options> <prompt...>: sets reply to yes, no, partially or diff
ask() {
    local options="$1" input
    shift
    while true; do
        echo -en "$* ${DIM}[$options]${NORMAL} "
        if ! IFS= read -r input; then
            echo ''
            echo 'Aborted, nothing was changed.' >&2
            exit 1
        fi
        case "${input,,}" in
            y | yes) reply=yes; return ;;
            n | no) reply=no; return ;;
            p | partially)
                if [[ "$options" == *partially* ]]; then
                    reply=partially
                    return
                fi
                ;;
            d | diff)
                if [[ "$options" == *diff* ]]; then
                    reply='diff'
                    return
                fi
                ;;
        esac
        echo "Please answer ${options//,/, }."
    done
}

# Packages that removing the given ones would take along. The planner log
# would be the only file the questions write to.
also_removed() {
    apt-get -s -o Dir::Log::Planner=/dev/null remove "$@" 2>/dev/null |
        sed -n 's/^Remv \([^ ]*\).*/\1/p' |
        grep -vxF -f <(printf '%s\n' "$@") || true
}

# pick_packages <install|remove> <noun> <packages...>: sets picked and
# declined
pick_packages() {
    local verb="$1" noun="$2" pkg extra also
    shift 2
    picked=()
    declined=()
    if (( $# > 1 )); then
        extra=''
        if [[ "$verb" == remove ]]; then
            mapfile -t also < <(also_removed "$@")
            if (( ${#also[@]} )); then
                extra="; also removes $(join "${also[@]}")"
            fi
        fi
        ask yes,no,partially \
            "Would you like to $verb all $noun packages" \
            "${DIM}($(join "$@")$extra)${NORMAL}?"
        case "$reply" in
            yes) picked=("$@"); return ;;
            no) declined=("$@"); return ;;
        esac
    fi
    for pkg; do
        extra=''
        if [[ "$verb" == remove ]]; then
            mapfile -t also < <(also_removed "$pkg")
            if (( ${#also[@]} )); then
                extra=" ${DIM}(also removes $(join "${also[@]}"))${NORMAL}"
            fi
        fi
        ask yes,no "Would you like to $verb ${BOLD}$pkg${NORMAL}$extra?"
        if [[ "$reply" == yes ]]; then
            picked+=("$pkg")
        else
            declined+=("$pkg")
        fi
    done
}

# The changed paths at or below $1
below() {
    local path
    for path in "${paths[@]}"; do
        if [[ "$path" == "$1" || "$path" == "${1%/}"/* ]]; then
            echo "$path"
        fi
    done
}

# The children of directory $1 that contain changes
children() {
    local path rest
    below "$1" | while IFS= read -r path; do
        rest="${path#"${1%/}"/}"
        echo "${1%/}/${rest%%/*}"
    done | LC_ALL=C sort -u
}

# Go down from $1 while it is a directory with a single changed child
collapse() {
    local path="$1"
    local -a kids
    while [[ ! -v "status[$path]" ]]; do
        mapfile -t kids < <(children "$path")
        (( ${#kids[@]} == 1 )) || break
        path="${kids[0]}"
    done
    echo "$path"
}

# $1 relative to directory $2, with a / for directories and a status tag
label() {
    local out="${1#"${2%/}"/}"
    if [[ ! -v "status[$1]" ]]; then
        out+=/
    elif [[ "${status[$1]}" != changed ]]; then
        out+=" (${status[$1]})"
    fi
    echo "$out"
}

show_diffs() {
    local path old_mode new_mode
    for path; do
        case "${status[$path]}" in
            new)
                diff -u --color=always --label /dev/null --label "$path" \
                    /dev/null "$clone/src$path" || true
                ;;
            removed)
                diff -u --color=always --label "$path" --label /dev/null \
                    "$path" /dev/null || true
                ;;
            changed)
                diff -u --color=always --label "$path" \
                    --label "$path (repo)" \
                    "$path" "$clone/src$path" || true
                old_mode="$(stat -c %a "$path")"
                new_mode="$(stat -c %a "$clone/src$path")"
                if [[ "$old_mode" != "$new_mode" ]]; then
                    echo "Mode of $path: $old_mode -> $new_mode"
                fi
                ;;
        esac
    done
}

# decide <answer> <paths...>
decide() {
    local answer="$1" path
    shift
    if [[ "$answer" == yes ]]; then
        for path; do
            if [[ "${status[$path]}" == removed ]]; then
                delete_files+=("$path")
            else
                update_files+=("$path")
            fi
        done
    else
        skipped_files+=("$@")
    fi
}

walk() {
    local node="$1" base kid
    local -a kids files entries=()
    base="$(collapse "$node")"

    if [[ -v "status[$base]" ]]; then
        local options=yes,no,diff
        while true; do
            case "${status[$base]}" in
                removed)
                    ask "$options" \
                        "Would you like to delete ${BOLD}$base${NORMAL}" \
                        "${DIM}(removed from the repo)${NORMAL}?"
                    ;;
                new)
                    ask "$options" \
                        "Would you like to update ${BOLD}$base${NORMAL}" \
                        "${DIM}(new)${NORMAL}?"
                    ;;
                *)
                    ask "$options" \
                        "Would you like to update ${BOLD}$base${NORMAL}?"
                    ;;
            esac
            [[ "$reply" == diff ]] || break
            show_diffs "$base" | less -FRX || true
            options=yes,no
        done
        decide "$reply" "$base"
        return
    fi

    mapfile -t kids < <(children "$base")
    for kid in "${kids[@]}"; do
        entries+=("$(label "$(collapse "$kid")" "$node")")
    done
    ask yes,no,partially \
        "Would you like to update all the contents of" \
        "${BOLD}$node${NORMAL}" \
        "${DIM}(includes $(join "${entries[@]}"))${NORMAL}?"
    if [[ "$reply" == partially ]]; then
        for kid in "${kids[@]}"; do
            walk "$kid"
        done
    else
        mapfile -t files < <(below "$base")
        decide "$reply" "${files[@]}"
    fi
}

# ------------------------------------------------------------------------------
# Questions, nothing is changed yet
# ------------------------------------------------------------------------------

echo -e "${DIM}Answer y(es), n(o), p(artially) or d(iff). Nothing changes" \
    "until you confirm at the end.${NORMAL}"
if (( ${#still_skipped[@]} )); then
    echo -e "${DIM}Not asking again about files you skipped before that" \
        "are unchanged in the repo since (${#still_skipped[@]}). Remove their" \
        "lines from $skip_file to be asked again.${NORMAL}"
fi
echo ''

install_packages=()
remove_packages=()
declined_install=()
declined_remove=()
update_files=()
delete_files=()
skipped_files=()

if (( ${#new_packages[@]} )); then
    pick_packages install new "${new_packages[@]}"
    install_packages=("${picked[@]}")
    declined_install=("${declined[@]}")
fi
if (( ${#dropped_packages[@]} )); then
    pick_packages remove dropped "${dropped_packages[@]}"
    remove_packages=("${picked[@]}")
    declined_remove=("${declined[@]}")
fi
if (( ${#paths[@]} )); then
    walk "$(collapse /)"
fi

# ------------------------------------------------------------------------------
# Confirmation
# ------------------------------------------------------------------------------

# summary <color> <title> <items...>: items indented below the title
summary() {
    local color="$1" title="$2" indent item
    shift 2
    (( $# )) || return 0
    indent="${title%%[! ]*}  "
    echo -e "${color}${title}${NORMAL}"
    for item; do
        echo "$indent$item"
    done
}

echo ''
echo -e "${BOLD}Summary${NORMAL}"
summary "$GREEN" 'Install packages:' "${install_packages[@]}"
summary "$RED" 'Remove packages:' "${remove_packages[@]}"
summary "$GREEN" 'Update files:' "${update_files[@]}"
summary "$RED" 'Delete files:' "${delete_files[@]}"
summary "$YELLOW" 'Do not install:' "${declined_install[@]}"
summary "$YELLOW" 'Do not remove:' "${declined_remove[@]}"
summary "$YELLOW" 'Skip files:' "${skipped_files[@]}"
summary "$YELLOW" 'Keep skipping files (unchanged in the repo):' \
    "${still_skipped[@]}"
echo "Record ${new:0:7} as the installed version in $commit_file"
if (( ${#skipped_files[@]} + ${#still_skipped[@]} )); then
    echo "Record the skipped files in $skip_file"
fi
echo ''

ask yes,no 'Would you like to perform the update?'
if [[ "$reply" == no ]]; then
    echo 'Nothing was changed.'
    exit 0
fi

# ------------------------------------------------------------------------------
# Update
# ------------------------------------------------------------------------------

export DEBIAN_FRONTEND=noninteractive
if (( ${#install_packages[@]} )); then
    apt-get update -qq
    apt-get install -y "${install_packages[@]}"
fi
if (( ${#remove_packages[@]} )); then
    apt-get remove -y "${remove_packages[@]}"
fi
if (( ${#update_files[@]} )); then
    printf '%s\n' "${update_files[@]#/}" |
        rsync -a --files-from=- "$clone/src/" /
fi
if (( ${#delete_files[@]} )); then
    rm -f -- "${delete_files[@]}"
fi
mkdir -p "${commit_file%/*}"
echo "$new" >"$commit_file"
# Removed files are not offered again anyway, so only the others are kept
for path in "${still_skipped[@]}" "${skipped_files[@]}"; do
    if [[ -v "version[$path]" ]]; then
        echo "${version[$path]} $path"
    fi
done | LC_ALL=C sort -k3 >"$skip_file"

echo ''
echo -e "${GREEN}Updated to ${new:0:7}.${NORMAL}"
echo ''

# ------------------------------------------------------------------------------
# init.sh and todo list
# ------------------------------------------------------------------------------

if [[ -n "$old" ]]; then
    if git -C "$clone" diff --quiet "$old" HEAD -- init.sh; then
        echo "init.sh is unchanged since ${old:0:7}."
    else
        {
            echo -e "${BOLD}Changes to init.sh since ${old:0:7}:${NORMAL}"
            git -C "$clone" diff --color=always "$old" HEAD -- init.sh
        } | less -FRX || true
    fi
else
    {
        echo -e "${BOLD}init.sh at ${new:0:7}:${NORMAL}"
        cat "$clone/init.sh"
    } | less -FRX || true
fi
echo ''

# touched <glob>: whether an updated or deleted file matches
touched() {
    local path
    for path in "${update_files[@]}" "${delete_files[@]}"; do
        # shellcheck disable=SC2053
        [[ "$path" == $1 ]] && return 0
    done
    return 1
}

echo -e "${BOLD}Todo${NORMAL}"
echo '- Read the init.sh changes above and apply any configuration' \
    'steps by hand.'
echo "- just, bws and pass-cli are not updated by 'just update'." \
    'Compare their versions with the ones in init.sh.'
if touched '/etc/systemd/*'; then
    echo "- Run 'systemctl daemon-reload'."
fi
if touched '/etc/systemd/user/*'; then
    echo "- Run 'systemctl --user daemon-reload' as each user" \
        "('just switch <user>')."
fi
if touched '/etc/modprobe.d/*' || touched '/etc/modules-load.d/*'; then
    echo "- Run 'update-initramfs -u -k all', reboot and run" \
        "'just module audit'."
fi
if touched '/etc/nftables*'; then
    echo "- Run 'systemctl restart nftables'."
fi
if touched '/etc/sysctl.d/*'; then
    echo "- Run 'sysctl --system'."
fi
if touched '/etc/ssh/*'; then
    echo "- Check the SSH configuration with 'sshd -t' and" \
        "'sshd -t -f /etc/ssh/recovery/sshd_config', then run" \
        "'systemctl restart ssh ssh-recovery'. Test a new login before" \
        'closing this session.'
fi
if touched '/etc/apt/*'; then
    echo "- Check the unattended upgrades with" \
        "'unattended-upgrade --dry-run -d'."
fi
if touched '/etc/containers/*'; then
    echo "- Restart the containers of each user with" \
        "'just quadlet restart' ('just switch <user>')."
fi
if touched '/etc/skel.d/*'; then
    echo '- The homes of existing users were not updated.' \
        'Copy the changes from /etc/skel.d/ over by hand.'
fi
if (( ${#skipped_files[@]} + ${#still_skipped[@]} \
    + ${#declined_install[@]} + ${#declined_remove[@]} )); then
    echo '- Left out below. Skipped files are offered again once they' \
        'change in the repo. Removed files and dropped packages are not' \
        'offered again.'
    summary "$YELLOW" '  Packages not installed:' "${declined_install[@]}"
    summary "$YELLOW" '  Packages not removed:' "${declined_remove[@]}"
    summary "$YELLOW" '  Files skipped:' "${skipped_files[@]}" \
        "${still_skipped[@]}"
fi
