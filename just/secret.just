import 'shared.just'

podman := require('podman')
driver := require('bws-driver')

default:
    just --list secret

secrets_file := containers / 'secrets'

[script]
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

# [arg("local", long, value="true")]
[script]
set name local='false':
    set -euo pipefail

    echo "Enter secret for '{{ name }}' (input will be hidden):"
    read -rs secret_value
    just secret set_direct {{ name }} "$secret_value" {{ local }}

# [arg("local", long, value="false")]
[script]
init name local='false':
    set -euo pipefail

    if [[ ! -f '{{ secrets_file }}' ]]; then
      echo "Error: User does not have a secrets file."
      exit 1
    fi

    value="$(awk -v target="{{ name }}" -F'=' '$1==target {print $2}' "$secrets_file" | xargs)"

    if [[ -z "$value" ]]; then
      echo "Error: Key '{{ name }}' not found."
      exit 1
    fi

    if [[ "$value" == "manual" ]]; then
      just secret set {{ name }} {{ local }}
    else
      secret_value=$(bash -c "$value")
      just secret set_direct {{ name }} "$secret_value" {{ local }}
    fi

pull name:
    just secret set_direct {{ name }} 'dummy' false true

# [arg("local", long, value="false")]
# [arg("pull", long, value="false")]
[private]
[script]
set_direct name value local='false' pull='false':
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
