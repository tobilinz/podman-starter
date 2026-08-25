import 'shared.just'

driver := 'test' # require('bws-driver')
this := "'" + just_executable() + "'" + " -f " + quote(source_file())

secrets_file := containers / 'secrets'

# List all commands
[script]
default:
    {{ this }} --list

    echo ''
    echo 'Secret files have to be named `secret` and be placed in {{ containers }}.'
    echo 'They consist of one KEY=COMMAND pair per line.'
    echo 'Where KEY is the key of the secret and COMMAND is a command to execute to generate the secret.'
    echo 'COMMAND can be one of the following:'
    echo '- manual: Forces the user to manually set the secret'
    echo '- auto NUMBER: Generate a base64 encoded secret that is NUMBER characters long'
    echo '- Any arbitrary command'

# List all secrets
[script]
ls:
    set -euo pipefail

    RED='\033[0;31m'
    GREEN='\033[0;32m'
    NORMAL='\033[0m'

    if [[ ! -f '{{ secrets_file }}' ]]; then
        echo "There are no secrets defined for user $USER."
        exit 0
    fi

    echo -e "Secrets for user $USER:"

    set_names=()
    unset_names=()

    while IFS='=' read -r name command || [[ -n "$name" ]]; do
        [[ -z "$name" || "$name" =~ ^# ]] && continue
        secret_name="$USER-$name"

        if podman secret exists "$secret_name"; then
            set_names+=("$name")
            continue
        fi

        unset_names+=("$name")
    done < '{{ secrets_file }}'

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
set_manual name local="false":
    set -euo pipefail

    read -rsp 'Enter secret (input is hidden): ' secret_value
    {{ this }} set_direct '{{ name }}' "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

# Set a secret to a random base64url string automatically
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[arg("character_count", pattern='[1-9][0-9]*', help="Length of the generated secret")]
[script]
set_random name character_count="32" local="false":
    set -euo pipefail

    secret_value="$(basenc -w 0 --base64url < /dev/urandom | head -c '{{ character_count }}')"
    {{ this }} set_direct '{{ name }}' "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

# Set a secret to stdout of an arbitrary command
[arg("name", help="Secret name")]
[arg("command", help="Command to execute")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
set_arbitrary name command local="false":
    set -euo pipefail

    secret_value="$(bash -c '{{ command }}')"
    {{ this }} set_direct '{{ name }}' "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

# Set a secret using its generator function defined in the 'secrets' file
[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
init name local="false":
    set -euo pipefail

    if [[ ! -f '{{ secrets_file }}' ]]; then
        echo 'Error: User does not have a secrets file.'
        exit 1
    fi

    value="$(awk -v target='{{ name }}' -F'=' '$1==target {print $2}' "$secrets_file" | xargs)"

    if [[ -z "$value" ]]; then
        echo "Error: Key '{{ name }}' not found."
        exit 1
    fi

    local_flag="$([[ '{{ local }}' == 'true' ]] && echo '--local')"

    case "$value" in 
        'manual')
            {{ this }} set_manual '{{ name }}' $local_flag
            ;;
        'auto')
            character_count="${value#auto}"
            character_count="${character_count// /}"

            if [[ ! "$character_count" =~ ^[0-9]*$ ]]; then
                echo "Error: Invalid character count '$character_count'. Must be a positive integer."
                exit 1
            fi

            {{ this }} set_random '{{ name }}' $character_count $local_flag
            ;;
        *)
            echo "To generate {{ name }}, the following command will be executed: $value"
            read -rp 'Do you want to execute that command? [y/N] ' response

            if [[ "$response" =~ ^[Yy]$ ]]; then
                {{ this }} set_arbitrary '{{ name }}' "$value" $local_flag
            else
                read -rp 'Do you want to set that secret (m)anually, (a)utomatically or (n)ot at all instead? [M/a/n] ' response

                if [[ "$response" =~ ^[Mm]$ ]]; then
                    {{ this }} set_manual '{{ name }}' $local_flag
                elif [[ "$response" =~ ^[Aa]$ ]]; then
                    read -rp 'How many characters should the secret have? ' response
                    {{ this }} set_random '{{ name }}' "$response" $local_flag
                else
                    echo 'Invalid choice. Aborting.'
                    exit 1
                fi
            fi
            ;;
    esac

# Pull secrets from the Bitwarden remote
pull name:
    {{ this }} set_direct '{{ name }}' 'dummy' --pull

# Private recipe to set a secret directly with its name and value
[arg("name", help="Secret name")]
[arg("pull", long, value="true", help="Pull the secret from Bitwarden. Ignores value")]
[arg("local", long, value="true", help="Only set the secret locally")]
[private]
[script]
set_direct name value local="false" pull="false":
    set -euo pipefail

    if [[ '{{ local }}' == 'true' ]]; then
        driver='file'
        driver_opts=''
    else
        driver='shell'
        driver_opts='list={{ driver }} list,lookup={{ driver }} lookup,store={{ driver }} store,delete={{ driver }} delete'
    fi

    secret_name="$USER-{{ name }}"
    export PULL_EXISTING='{{ pull }}'
    printf '%s' '{{ value }}' | \
    podman secret create \
        --driver="$driver" \
        --driver-opts="$driver_opts" \
        "$secret_name" -
