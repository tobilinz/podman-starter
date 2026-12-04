import 'shared.just'

user_driver := executable_directory() / 'secrets-driver'
system_driver := '/usr/local/bin/secrets-driver'
# MAke canonicalize fail on broken links as well
linked := 'test -e "$1" || test -L "$1" && echo true || echo false'

export DRIVER_FILE := canonicalize(if shell(linked, user_driver) == 'true' {
    user_driver
} else if shell(linked, system_driver) == 'true' {
    system_driver
} else {
    require('bws-driver')
})
export SECRETS_FILE := CONTAINERS / 'secrets'

this := quote(just_executable()) + " -f " + quote(source_file())

# List all commands
[script]
default:
    {{ this }} --list

    echo ''
    echo "Secret files have to be named 'secrets' and be placed in $CONTAINERS."
    echo 'They consist of one KEY=COMMAND pair per line.'
    echo 'Where KEY is the key of the secret and COMMAND is a command' \
        'to execute to generate the secret.'
    echo 'COMMAND can be one of the following:'
    echo '- manual: Forces the user to manually set the secret'
    echo '- random NUMBER: Generate a base64 encoded secret' \
        'that is NUMBER characters long. Default for NUMBER: 32'
    echo '- Any arbitrary command'

# List all secrets
[script]
ls:
    set -euo pipefail

    RED='\033[0;31m'
    GREEN='\033[0;32m'
    NORMAL='\033[0m'

    if [[ ! -f "$SECRETS_FILE" ]]; then
        echo "There are no secrets defined for user $USER."
        exit 0
    fi

    echo -e "Secrets for user $USER:"

    set_names=()
    unset_names=()

    while IFS= read -r name; do
        [[ -z "$name" || "$name" =~ ^# ]] && continue

        if podman secret exists "$name"; then
            set_names+=("$name")
            continue
        fi

        unset_names+=("$name")
    done < <(kv-reader "$SECRETS_FILE" --keys)

    secrets="$(printf "%s, " "${set_names[@]}")"
    echo "{{ GREEN }}- Set  : ${secrets%, }{{ NORMAL }}"
    secrets="$(printf "%s, " "${unset_names[@]}")"
    echo "{{ RED }}- Unset: ${secrets%, }{{ NORMAL }}"

    echo ''
    echo "Remove set secrets using 'podman secret rm <secret name>'."

# Set a secret manually
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
set_manual $name $local="false":
    set -euo pipefail

    read -rsp 'Enter secret (input is hidden): ' secret_value
    echo ""

    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    printf '%s' "$secret_value" |
        {{ this }} set_direct "$name" "${local_flag[@]}"

# Set a secret to a random base64url string automatically
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[arg("character_count", pattern='[1-9][0-9]*', help="Length of the generated secret")]
[script]
set_random $name $character_count="32" $local="false":
    set -euo pipefail

    # Can't use openssl because it inserts newlines past a certain character
    # count. Those break how podman stores secrets.
    secret_value="$(head -c "$character_count" < /dev/urandom |
        basenc -w 0 --base64url | head -c "$character_count")"

    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    printf '%s' "$secret_value" |
        {{ this }} set_direct "$name" "${local_flag[@]}"

# Set a secret to stdout of an arbitrary command
[arg("name", help="Secret name")]
[arg("command", help="Command to execute")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
set_arbitrary $name $command $local="false":
    set -euo pipefail

    secret_value="$(bash -c "$command")"

    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    printf '%s' "$secret_value" |
        {{ this }} set_direct "$name" "${local_flag[@]}"

# Set a secret using its generator function defined in the 'secrets' file
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
init $name $local="false":
    set -euo pipefail

    if [[ ! -r "$SECRETS_FILE" ]]; then
        echo 'Error: User does not have a readable secrets file.' >&2
        exit 1
    fi

    command=$(kv-reader "$SECRETS_FILE" "$name")
    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    if [[ "$command" == 'manual' ]]; then
        {{ this }} set_manual "$name" "${local_flag[@]}"
    elif [[ "$command" =~ ^random([[:space:]]+([1-9][0-9]*))?$ ]]; then
        {{ this }} set_random "$name" "${BASH_REMATCH[2]:-32}" \
            "${local_flag[@]}"
    else
        echo "To generate {{ name }}," \
            "the following command will be executed: $command"
        read -rp 'Do you want to execute that command? [y/N] ' response

        if [[ "$response" =~ ^[Yy]$ ]]; then
            {{ this }} set_arbitrary "$name" "$command" "${local_flag[@]}"
        else
            prompt='Do you want to set that secret (m)anually, (r)andomly'
            prompt+=' or (n)ot at all instead? [M/r/n] '
            read -rp "$prompt" response

            if [[ "$response" =~ ^[Mm]$ ]]; then
                {{ this }} set_manual "$name" "${local_flag[@]}"
            elif [[ "$response" =~ ^[Rr]$ ]]; then
                read -rp 'How many characters should the secret have? ' response
                {{ this }} set_random "$name" "$response" "${local_flag[@]}"
            else
                echo 'Invalid choice. Aborting.'
                exit 1
            fi
        fi
    fi

# Pull secrets from the remote
pull $name:
    printf 'dummy' | {{ this }} set_direct "$name" --pull

# Private recipe to set a secret directly with its name and value
[arg("name", help="Secret name")]
[arg("pull", long, value="true", help="Pull the secret from the remote. Ignores value")]
[arg("local", long, value="true", help="Only set the secret locally")]
[private]
[script]
set_direct $name $local="false" $pull="false":
    set -euo pipefail

    if [[ "$local" == 'true' ]]; then
        driver_args=(--driver=file)
    else
        # The driver checks this too, but podman hides its error behind
        # 'exit status 125'
        vars="${DRIVER_FILE##*/}"
        vars="${vars%-driver}-vars"
        user_vars="${XDG_CONFIG_HOME:-$HOME/.config}/$vars"
        system_vars="/etc/unsafe_$vars"
        if [[ -f "$user_vars" ]]; then
            vars_file="$user_vars"
            mode="$(stat -L -c '%a' -- "$vars_file")"
            if (( 8#$mode & 8#7177 )); then
                printf "Error: '%s' has mode %04o, at most 0600 is allowed.\n" \
                    "$vars_file" "$((8#$mode))" >&2
                echo "Fix it with 'chmod 600 $vars_file'." >&2
                exit 1
            fi
        elif [[ -f "$system_vars" ]]; then
            vars_file="$system_vars"
        else
            echo "Error: $DRIVER_FILE needs a credentials file at" \
                "'$user_vars' or '$system_vars'. See the README." >&2
            exit 1
        fi
        if [[ ! -r "$vars_file" ]]; then
            echo "Error: $USER cannot read '$vars_file'." >&2
            exit 1
        fi

        opts="list=$DRIVER_FILE list,lookup=$DRIVER_FILE lookup"
        opts+=",store=$DRIVER_FILE store,delete=$DRIVER_FILE delete"
        driver_args=(--driver=shell --driver-opts="$opts")
    fi

    export PULL_EXISTING="$pull"
    export SECRET_NAME="$name"

    podman secret create "${driver_args[@]}" "$name" -
