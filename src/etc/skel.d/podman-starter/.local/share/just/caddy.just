import? '/usr/local/share/just/shared.just'

# For development
import? '../../../../../../usr/local/share/just/shared.just'

this := quote(just_executable()) + " -f " + quote(source_file())

# List all commands
default:
    {{ this }} --list

# Run a caddy command by spinning up a separate caddy instance
run *command:
    podman run --rm -v="$CONTAINERS/config/Caddyfile:/etc/caddy/Caddyfile" \
        -w=/etc/caddy docker.io/library/caddy:2-alpine caddy {{ command }}

# Format the caddyfile
fmt: (run "fmt --overwrite")

# Reload caddy (useful after the caddyfile was edited for example)
reload: fmt
    podman exec -w /etc/caddy systemd-caddy caddy reload
