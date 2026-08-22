import 'shared.just'

podman := require('podman')
driver := require('bws-driver')
this := just_executable() + " -f " + quote(source_file())

secrets_file := containers / 'secrets'

[script]
# List all commands
default:
    {{ this }} --list

    echo 'Secret files have to be named `secret` and be placed in {{ containers }}.'
    echo 'They consist of one KEY=COMMAND pair per line.'
    echo 'Where KEY is the key of the secret and COMMAND is a command to execute to generate the secret.'
    echo 'COMMAND can be one of the following:'
    echo '- manual: Forces the user to manually set the secret'
    echo '- auto NUMBER: Generate a base64 encoded secret that is NUMBER characters long'
    echo '- Any arbitrary command'

[script]
# List all secrets
ls:
    set -euo pipefail

    GRAY='\033[0;90m'

    [[ ! -f '{{ secrets_file }}' ]] && continue

    echo -e "Secrets for user $USER:"

    set_names=()
    unset_names=()

    while IFS='=' read -r name command || [[ -n "$name" ]]; do
      [[ -z "$name" || "$name" =~ ^# ]] && continue
      secret_name="$USER-$name"

      if {{ podman }} secret exists "$secret_name"; then
        set_names+=("$name")
        continue
      fi

      unset_names+=("$name")
    done < '{{ secrets_file }}'

    secrets=$(printf "%s, " "${set_names[@]}")
    echo "{{ GREEN }}- Set  : ${secrets%, }{{ NORMAL }}"
    secrets=$(printf "%s, " "${unset_names[@]}")
    echo "{{ RED }}- Unset: ${secrets%, }{{ NORMAL }}"

    echo ""

    echo -e "Remove set secrets using 'podman secret rm <secret name>'."
    echo -e "Set unset secrets from a remote value using 'just secret pull <secret name>'."
    echo -e "Set unset secrets automatically using 'just secret init <secret_name>'."
    echo -e "Set unset secrets manually using'just secret set <secret_name>'."

[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
# Set a secret manually
set_manual name local:
    set -euo pipefail

    read -rsp 'Enter secret (input is hidden): ' secret_value
    {{ this }} set_direct {{ name }} "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

[arg("name", help="Secret name")]
[arg("character_count", pattern='[1-9][0-9]*', help="Length of the generated secret")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
# Set a secret to a random base64url string automatically 
set_auto name character_count local:
    set -euo pipefail

    secret_value=$(basenc -w 0 --base64url < /dev/urandom | head -c '{{ character_count }}')
    {{ this }} set_direct {{ name }} "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

[arg("name", help="Secret name")]
[arg("command", help="Command to execute")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
# Set a secret to stdout of an arbitrary command
set_arbitrary name command local:
    set -euo pipefail

    secret_value=$(bash -c '{{ command }}')
    {{ this }} set_direct {{ name }} "$secret_value" $([[ '{{ local }}' == 'true' ]] && echo '--local')

[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[script]
# Set a secret using its generator function defined in the 'secrets' file
init name local:
    set -euo pipefail

    if [[ ! -f '{{ secrets_file }}' ]]; then
      echo "Error: User does not have a secrets file."
      exit 1
    fi

    value="$(awk -v target='{{ name }}' -F'=' '$1==target {print $2}' "$secrets_file" | xargs)"

    if [[ -z "$value" ]]; then
      echo "Error: Key '{{ name }}' not found."
      exit 1
    fi

    command="${str%% *}"
    secret_value=""

    case "$value" in 
        "manual")
            {{ this }} set_manual '{{ name }}' $([[ '{{ local }}' == 'true' ]] && echo '--local')
            ;;
        "auto")
            character_count="${str#* }"
            {{ this }} set_auto '{{ name }}' "$character_count" $([[ '{{ local }}' == 'true' ]] && echo '--local')
            ;;
        *)
            echo "To generate {{ name }}, the following command will be executed: $value"
            read -rp 'Do you want to execute that command? [y/N] ' response

            if [[ "$response" =~ ^[Yy]$ ]]; then
                {{ this }} set_arbitrary '{{ name }}' "$value" $([[ '{{ local }}' == 'true' ]] && echo '--local')
            else
                read -rp 'Do you want to set that secret (m)anually, (a)utomatically or (n)ot at all instead? [M/a/n] ' response
                
                if [[ "$response" =~ ^[Mm]$ ]]; then
                    {{ this }} set_manual '{{ name }}' $([[ '{{ local }}' == 'true' ]] && echo '--local')
                elif [[ "$response" =~ ^[Aa]$ ]]
                    read -rp 'How many characters should the secret have? ' response
                    {{ this }} set_auto '{{ name }}' "$response" $([[ '{{ local }}' == 'true' ]] && echo '--local')
                else
                    echo "Invalid choice. Aborting."
                    exit 1
                fi
            fi
            ;;
    esac

# Pull secrets from Bitwarden
pull name:
    {{ this }} set_direct {{ name }} 'dummy' --pull

[arg("name", help="Secret name")]
[arg("local", long, value="true", help="Only set the secret locally")]
[arg("pull", long, value="true", help="Pull the secret from Bitwarden. Ignores value")]
[private]
[script]
# Private recipe to set a secret directly with its name and value
set_direct name value local pull:
    set -euo pipefail

    driver="shell"
    driver_opts="list={{ driver }} list,lookup={{ driver }} lookup,store={{ driver }} store,delete={{ driver }} delete"
    if [[ '{{ local }}' == "true" ]]; then
      driver="file"
      driver_opts=""
    fi

    export NOTE=$"User: $USER\nName: {{ name }}"
    export PULL_EXISTING='{{ pull }}'
    printf '%s' '{{ value }}' | \
    {{ podman }} secret create \
      --driver=$driver \
      --driver-opts="$driver_opts" \
      "{{ name }}" -
