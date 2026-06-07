import 'shared.just'

rg := require('rg')
podman := require('podman')

default:
    just --list quadlet

reload:
    systemctl --user daemon-reload

dry-run: reload
    /usr/lib/systemd/system-generators/podman-system-generator --user --dryrun

analyze service: reload
    units="$(systemctl --user list-unit-files --type=service '{{ service }}*.service' -q | awk  '{print $1}')"; \
    [ -z "$units" ] || { echo "Verifying: "; echo $units; systemd-analyze --user --generators=true verify $units; }; \
    [ -n "$units" ] || echo "No units found."

log name:
    journalctl --user -eu {{ name }}.service

[script]
save-log name:
    set -euo pipefail

    LOG_FILE="$HOME/{{ name }}.log"
    journalctl --user -u {{ name }}.service --output=cat > "$LOG_FILE"
    echo "Saved log file to $LOG_FILE"

# [arg("volumes", long, value="false")]
[script]
stop destroy-volumes='false':
    set -euo pipefail

    just quadlet stop-containers
    just quadlet stop-networks

    if [[ '{{ destroy-volumes }}' == "true" ]]; then
      just quadlet stop-volumes {{ destroy-volumes }}
    fi

[script]
stop-containers: reload
    set -euo pipefail

    containers=$({{ podman }} container ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $containers; do
      systemctl --user stop "${service}.service"
    done

[script]
stop-networks destroy='true': reload
    set -euo pipefail

    networks=$({{ podman }} network ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $networks; do
      systemctl --user stop "${service}.service"

      if [ '{{ destroy }}' == 'true' ]; then
        {{ podman }} network rm "$service"
      fi
    done

[script]
stop-volumes destroy='false': reload
    set -euo pipefail

    volumes=$({{ podman }} volume ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $volumes; do
      systemctl --user stop "${service}.service"

      if [ '{{ destroy }}' == 'true' ]; then
        {{ podman }} volume rm "$service"
      fi
    done

[script]
list-services: reload
    set -euo pipefail

    containers=$({{ podman }} container ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    networks=$({{ podman }} network ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    volumes=$({{ podman }} volume ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')

    echo -e "Services currently running in podman: "
    echo -e "Containers:\n$containers\nNetworks:\n$networks\nVolumes:\n$volumes"

    echo -e "Services registered by systemd: "

[script]
restart: reload
    set -euo pipefail

    just quadlet stop || true

    wants_list=$(systemctl --user show -p Wants default.target --value | tr ' ' '\n' | sed 's/\.service$//')

    matches=()
    for file_path in {{ containers / 'systemd' }}/*; do
      [ -e "$file_path" ] || continue
      filename=$(basename "$file_path")
      filename_no_ext="${filename%.*}"

      if echo "$wants_list" | {{ rg }} -qw "$filename_no_ext"; then
        matches+=("$filename_no_ext")
      fi
    done

    if [ ${#matches[@]} -eq 0 ]; then
      echo "No files to start found."
    else
      echo "Starting: $matches"
      systemctl --user start "${matches[@]}"
    fi
