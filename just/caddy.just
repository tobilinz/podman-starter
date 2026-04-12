import 'shared.just'

default:
  just --list caddy

run *command:
  podman run --rm -v={{containers}}/caddy/config/Caddyfile:/etc/caddy/Caddyfile -w=/etc/caddy docker.io/library/caddy caddy {{command}}

fmt: (run "fmt --overwrite")

reload: (fmt)
  podman exec -w /etc/caddy systemd-caddy-server caddy reload
