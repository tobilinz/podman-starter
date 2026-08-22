import 'shared.just'

rg := require('rg')
podman := require('podman')
this := just_executable() + " -f " + quote(source_file())

# List all commands
default:
    {{ this }} --list quadlet

# Reload SystemD (otherwise changes in files will not be applied)
reload:
    systemctl --user daemon-reload

# See, what Podman quadlets would be transpiled to
dry-run: reload
    /usr/lib/systemd/system-generators/podman-system-generator --user --dryrun

[arg("service", help="Name of the service to analyze")]
[script]
# Analyze quadlet files of a service for issues
analyze service: reload
    set -euo pipefail

    units="$(systemctl --user list-unit-files --type=service '{{ service }}*.service' -q | awk  '{print $1}')"
    
    if [[ -z "$units" ]]; then
        echo "Verifying: "
        echo "$units"
        systemd-analyze --user --generators=true verify $units
    else
        echo "No units found."
    fi

[arg("service", help="Name of the service to show the logs for")]
# Follow live logs for a service
log service:
    journalctl --user -eu {{ service }}.service

[arg("service", help="Name of the service to save the logs for")]
[script]
# Save logs to $HOME
save-log service:
    set -euo pipefail

    LOG_FILE="$HOME/{{ service }}.log"
    journalctl --user -u {{ service }}.service --output=cat > "$LOG_FILE"
    echo "Saved log file to $LOG_FILE"

[arg("volumes", long, value="true", help="Stop volume services as well")]
[script]
# Stop all container and network services. (And optionally volume services as well). This does not destroy anything
stop volumes:
    set -euo pipefail

    {{ this }} quadlet stop-containers
    {{ this }} quadlet stop-networks

    if [[ '{{ volumes }}' == "true" ]]; then
      {{ this }} quadlet stop-volumes {{ volumes }}
    fi

[script]
# Stop all container services
stop-containers:
    set -euo pipefail

    containers=$({{ podman }} container ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $containers; do
      systemctl --user stop "${service}.service"
    done

[arg("destroy", help="Destroy networks as well")]
[script]
# Stop all network services
stop-networks destroy='true':
    set -euo pipefail

    networks=$({{ podman }} network ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $networks; do
      systemctl --user stop "${service}.service"

      if [ '{{ destroy }}' == 'true' ]; then
        {{ podman }} network rm "$service"
      fi
    done

[script]
# Stop all volume services
stop-volumes:
    set -euo pipefail

    volumes=$({{ podman }} volume ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    for service in $volumes; do
      systemctl --user stop "${service}.service"

    done

[script]
# List all running Podman services
list-services: reload
    set -euo pipefail

    containers=$({{ podman }} container ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    networks=$({{ podman }} network ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')
    volumes=$({{ podman }} volume ls --format "{{{{.Names}}" | {{ rg }} "^systemd-" | sed 's/^systemd-//')

    echo -e "Services currently running in podman: "
    echo -e "Containers:\n$containers\nNetworks:\n$networks\nVolumes:\n$volumes"

[script]
# Restart all Podman services. Only starts services that would autostart anyway again
restart:
    set -euo pipefail

    {{ this }} quadlet stop || true
    {{ this }} reload || true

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
