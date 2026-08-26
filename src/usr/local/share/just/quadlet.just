import 'shared.just'

podman-system-generator := '/usr/lib/systemd/system-generators/podman-system-generator'

this := "'" + just_executable() + "'" + " -f " + quote(source_file())

# List all commands
default:
    {{ this }} --list

# Reload SystemD (otherwise changes in files will not be applied)
reload:
    systemctl --user daemon-reload

# Start a SystemD service
start service: reload
    systemctl --user start '{{ service }}'

# Restart a failed service
reset-faileda service:
    systemctl --user reset-failed '{{ service }}' 

# See, what Podman quadlets would be transpiled to
dry-run: reload
    '{{ podman-system-generator }}' --user --dryrun

# Analyze quadlet files of a service for issues
[arg("service", help="Name of the service to analyze")]
[script]
analyze service: reload
    set -euo pipefail

    units="$(systemctl --user list-unit-files --type=service '{{ service }}*.service' -q | awk '{print $1}')"

    if [[ -n "$units" ]]; then
        echo 'Verifying: '
        echo "$units"
        systemd-analyze --user --generators=true verify $units
    else
        echo 'No units found.'
    fi

# Follow live logs for a service
[arg("service", help="Name of the service to show the logs for")]
log service:
    journalctl --user -eu '{{ service }}.service'

# Save logs to $HOME
[arg("service", help="Name of the service to save the logs for")]
[script]
save-log service:
    set -euo pipefail

    LOG_FILE="$HOME/{{ service }}.log"
    journalctl --user -u '{{ service }}.service' --output=cat > "$LOG_FILE"
    echo "Saved log file to $LOG_FILE"

# Stop all container and network services. (And optionally volume services as well). This does not destroy anything
[arg("volumes", long, value="true", help="Stop volume services as well")]
[script]
stop volumes="false":
    set -euo pipefail

    {{ this }} stop-containers
    {{ this }} stop-networks

    if [[ '{{ volumes }}' == 'true' ]]; then
        {{ this }} stop-volumes
    fi

# Stop all container services
[script]
stop-containers:
    set -euo pipefail

    containers=$(podman container ls --format '{{{{.Names}}' | sed 's/^systemd-//')
    [ -n "$containers" ] || { echo 'No containers active.'; exit 0; }
    for service in $containers; do
        systemctl --user stop "${service}.service"
    done

# Stop all network services
[arg("no-destroy", long, value="true", help="Do not destroy networks")]
[script]
stop-networks no-destroy="false":
    set -euo pipefail

    networks=$(podman network ls --format '{{{{.Names}}' | sed 's/^systemd-//')
    [ -n "$networks" ] || { echo 'No networks active.'; exit 0; }
    for service in $networks; do
        systemctl --user stop "${service}.service"

        if [ '{{ no-destroy }}' != 'true' ]; then
            podman network rm "$service"
        fi
    done

# Stop all volume services
[script]
stop-volumes:
    set -euo pipefail

    volumes=$(podman volume ls --format '{{{{.Names}}' | sed 's/^systemd-//')
    [ -n "$volumes" ] || { echo 'No volumes active.'; exit 0; }
    for service in $volumes; do
        systemctl --user stop "${service}.service"
    done

# List all running Podman services
[script]
list-services: reload
    set -euo pipefail

    containers=$(podman container ls --format '{{{{.Names}}' | sed 's/^systemd-//')
    networks=$(podman network ls --format '{{{{.Names}}' | sed 's/^systemd-//')
    volumes=$(podman volume ls --format '{{{{.Names}}' | sed 's/^systemd-//')

    echo -e 'Services currently running in podman: '
    echo -e "Containers:\n$containers\nNetworks:\n$networks\nVolumes:\n$volumes"

# Restart all Podman services. Only starts services that would autostart anyway again
[script]
restart:
    set -euo pipefail

    {{ this }} stop || true
    {{ this }} reload || true

    wants=" $(systemctl --user show -p Wants --value default.target) "

    matches=()
    for file_path in '{{ containers / 'systemd' }}'/*.container; do
        [ -e "$file_path" ] || continue
        unit="$(basename "$file_path" .container).service"
        [[ $wants == *" $unit "* ]] && matches+=("$unit")
    done

    if [ ${#matches[@]} -eq 0 ]; then
        echo 'No autostart containers found.'
    else
        echo "Starting: ${matches[*]}"
        systemctl --user start "${matches[@]}"
    fi
