import 'shared.just'

export PODMAN_SYSTEM_GENERATOR := '/usr/lib/systemd/system-generators/podman-system-generator'

this := quote(just_executable()) + " -f " + quote(source_file())

# List all commands
default:
    {{ this }} --list

# Reload SystemD (otherwise changes in files will not be applied)
reload:
    systemctl --user daemon-reload

# Start a SystemD service
start $service: reload
    systemctl --user start "$service"

# Restart a failed service
reset-failed $service:
    systemctl --user reset-failed "$service"

# See, what Podman quadlets would be transpiled to
dry-run: reload
    $PODMAN_SYSTEM_GENERATOR --user --dryrun

# Analyze quadlet files of a service for issues
[arg("service", help="Name of the service to analyze")]
[script]
analyze $service: reload
    set -euo pipefail

    units="$(systemctl --user list-unit-files --type=service \
        "$service*.service" -q | awk '{print $1}')"

    if [[ -n "$units" ]]; then
        echo 'Verifying: '
        echo "$units"
        systemd-analyze --user --generators=true verify $units
    else
        echo 'No units found.'
    fi

# Follow live logs for a service
[arg("service", help="Name of the service to show the logs for")]
log $service:
    journalctl --user -fu "$service.service"

# Save logs to $HOME
[arg("service", help="Name of the service to save the logs for")]
[script]
save-log $service:
    set -euo pipefail

    LOG_FILE="$HOME/$service.log"
    journalctl --user -u "$service.service" --output=cat > "$LOG_FILE"
    echo "Saved log file to $LOG_FILE"

# Stop all container and network services. (And optionally volume services as well). This does not destroy anything
[arg("volumes", long, value="true", help="Stop volume services as well")]
[script]
stop $volumes="false":
    set -euo pipefail

    {{ this }} stop-containers
    {{ this }} stop-networks

    if [[ "$volumes" == 'true' ]]; then
        {{ this }} stop-volumes
    fi

# Stop all container services
[script]
stop-containers:
    set -euo pipefail

    containers=$(podman container ls --format '{{{{.Names}}' |
        sed 's/^systemd-//')
    [ -n "$containers" ] || { echo 'No containers active.'; exit 0; }
    for service in $containers; do
        systemctl --user stop "${service}.service"
    done

# Stop all network services
[arg("no_destroy", long, value="true", help="Do not destroy networks")]
[script]
stop-networks $no_destroy="false":
    set -euo pipefail
    shopt -s nullglob

    files=("$CONTAINERS/systemd"/*.network)
    if [ ${#files[@]} -eq 0 ]; then
        echo 'No network quadlets found.'
        exit 0
    fi

    for file_path in "${files[@]}"; do
        name="$(basename "$file_path" .network)"

        unit="${name}-network.service"
        network="$(sed -nE \
            's/^[[:space:]]*NetworkName[[:space:]]*=[[:space:]]*(.+)$/\1/p' \
            "$file_path" | tail -n1)"
        network="${network:-systemd-$name}"

        systemctl --user stop "$unit"

        if [ "$no_destroy" != 'true' ] && podman network exists "$network"; then
            podman network rm "$network"
        fi
    done

# Stop all volume services
[script]
stop-volumes:
    set -euo pipefail
    shopt -s nullglob

    files=("$CONTAINERS/systemd"/*.volume)
    if [ ${#files[@]} -eq 0 ]; then
        echo 'No volume quadlets found.'
        exit 0
    fi

    for file_path in "${files[@]}"; do
        name="$(basename "$file_path" .volume)"

        unit="${name}-volume.service"
        volume="$(sed -nE \
            's/^[[:space:]]*VolumeName[[:space:]]*=[[:space:]]*(.+)$/\1/p' \
            "$file_path" | tail -n1)"
        volume="${volume:-systemd-$name}"

        systemctl --user stop "$unit"

        if podman volume exists "$volume"; then
            podman volume rm "$volume"
        fi
    done

# List all running Podman services
[script]
list-services: reload
    set -euo pipefail

    containers=$(podman container ls --format '{{{{.Names}}' |
        sed 's/^systemd-//')
    networks=$(podman network ls --format '{{{{.Name}}' |
        sed 's/^systemd-//')
    volumes=$(podman volume ls --format '{{{{.Name}}' |
        sed 's/^systemd-//')

    echo -e 'Services currently running in podman: '
    echo -e "Containers:\n$containers\nNetworks:\n$networks\nVolumes:\n$volumes"

# Restart one service, or every Podman service. Restarting everything only starts services that would autostart anyway again
[arg("service", help="Name of a single service to restart. Restarts everything if omitted")]
[script]
restart $service="": reload
    set -euo pipefail

    if [[ -n "$service" ]]; then
        systemctl --user restart "$service"
        exit 0
    fi

    {{ this }} stop || true
    {{ this }} reload || true

    wants=" $(systemctl --user show -p Wants --value default.target) "

    matches=()
    for file_path in "$CONTAINERS/systemd"/*.container; do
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

# Update all services
[script]
update: reload
    podman auto-update

# Rebuild locally built images ('.build' quadlets) and restart the running containers that use them
rebuild:
    podman-rebuild
