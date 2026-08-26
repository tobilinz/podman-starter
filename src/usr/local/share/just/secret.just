import 'shared.just'

export DRIVER_FILE := require('bws-driver')
export SECRETS_FILE := CONTAINERS / 'secrets'

this := quote(just_executable()) + " -f " + quote(source_file())

# List all commands
[script]
default:
    {{ this }} --list

    echo ''
    echo "Secret files have to be named `secret` and be placed in $CONTAINERS."
    echo 'They consist of one KEY=COMMAND pair per line.'
    echo 'Where KEY is the key of the secret and COMMAND is a command to execute to generate the secret.'
    echo 'COMMAND can be one of the following:'
    echo '- manual: Forces the user to manually set the secret'
    echo '- random NUMBER: Generate a base64 encoded secret that is NUMBER characters long. Default for NUMBER: 32'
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

    while IFS='=' read -r name command || [[ -n "$name" ]]; do
        [[ -z "$name" || "$name" =~ ^# ]] && continue

        if podman secret exists "$name"; then
            set_names+=("$name")
            continue
        fi

        unset_names+=("$name")
    done < "§SECRETS_FILE"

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

    printf '%s' "$secret_value" | {{ this }} set_direct "$name" "$secret_value" "${local_flag[@]}"

# Set a secret to a random base64url string automatically
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[arg("character_count", pattern='[1-9][0-9]*', help="Length of the generated secret")]
[script]
set_random $name $character_count="32" $local="false":
    set -euo pipefail

    # Can't use openssl because it inserts newlines past a certain character count. Those break how podman stores secrets.
    secret_value="$(head -c "$character_count" < /dev/urandom | basenc -w 0 --base64url | head -c "$character_count")"

    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    printf '%s' "$secret_value" | {{ this }} set_direct "$name" "$secret_value" "${local_flag[@]}"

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

    printf '%s' "$secret_value" | {{ this }} set_direct "$name" "$secret_value" "${local_flag[@]}"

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

    line_number=0
    command=''
    found='false'
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((++line_number))

        [[ -z "$line" || "$line" == \#* ]] && continue

        if [[ "$line" != *'='* ]]; then
            echo "Error: Malformed line at line $line_number: '$line'" >&2
            echo 'Each line has to be of the following format: name=value' >&2
            exit 1
        fi

        key="${line%%=*}"
        if [[ "$key" == "$name" ]]; then
            command="${line#*=}"
            found='true'
            break
        fi
    done < "$SECRETS_FILE"

    if [[ "$found" != 'true' ]]; then
        echo "Error: Key '$name' not found in $SECRETS_FILE." >&2
        exit 1
    fi

    local_flag=()
    if [[ "$local" == 'true' ]]; then
        local_flag=(--local)
    fi

    case "$value" in 
        'manual')
            {{ this }} set_manual "$name" "${local_flag[@]}"
            ;;
        'random'*)
            character_count="${value#random}"
            character_count="${character_count// /}"

            if [[ ! "$character_count" =~ ^[0-9]*$ ]]; then
                echo "Error: Invalid character count '$character_count'. Must be a positive integer."
                exit 1
            fi

            {{ this }} set_random "$name" $character_count "${local_flag[@]}"
            ;;
        *)
            echo "To generate {{ name }}, the following command will be executed: $value"
            read -rp 'Do you want to execute that command? [y/N] ' response

            if [[ "$response" =~ ^[Yy]$ ]]; then
                {{ this }} set_arbitrary "$name" "$value" "${local_flag[@]}"
            else
                read -rp 'Do you want to set that secret (m)anually, (r)andomly or (n)ot at all instead? [M/r/n] ' response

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
            ;;
    esac

# Pull secrets from the Bitwarden remote
pull $name:
    printf 'dummy' | {{ this }} set_direct "$name" --pull

# Private recipe to set a secret directly with its name and value
[arg("name", help="Secret name")]
[arg("pull", long, value="true", help="Pull the secret from Bitwarden. Ignores value")]
[arg("local", long, value="true", help="Only set the secret locally")]
[private]
[script]
set_direct $name $local="false" $pull="false":
    set -euo pipefail

    if [[ "$local" == 'true' ]]; then
        driver='file'
        driver_opts=''
    else
        driver='shell'
        driver_opts="list=$DRIVER_FILE list,lookup=$DRIVER_FILE lookup,store=$DRIVER_FILE store,delete=$DRIVER_FILE delete"
    fi

    export PULL_EXISTING="$PULL"
    export SECRET_NAME="$name"

    podman secret create \
        --driver="$driver" \
        --driver-opts="$driver_opts" \
        "$name" -
