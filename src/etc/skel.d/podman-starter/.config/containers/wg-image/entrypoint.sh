#!/bin/bash
set -e

# FORWARDS="listenport=[target-ipv6]:port ..."
# 'read -a' splits without glob expansion: '[...]' would otherwise be a pattern
read -ra forwards <<<"${FORWARDS:-}"
if (( ${#forwards[@]} == 0 )); then
  echo 'FORWARDS is empty, nothing to forward.' >&2
  exit 1
fi
for f in "${forwards[@]}"; do
  if [[ ! "$f" =~ ^[0-9]+=.+:[0-9]+$ ]]; then
    echo "Invalid FORWARDS entry '$f', expected listenport=[target-ipv6]:port." >&2
    exit 1
  fi
done

wg-quick up wg0

pids=()
for f in "${forwards[@]}"; do
  lport=${f%%=*}
  target=${f#*=}
  setpriv --reuid=nobody --regid=nogroup --clear-groups \
  socat TCP6-LISTEN:"$lport",fork,reuseaddr TCP6:"$target" &
  pids+=($!)
done

# '|| true': with 'set -e', a failed kill would skip 'wg-quick down'
cleanup() { kill "${pids[@]}" 2>/dev/null || true; wg-quick down wg0; exit 0; }
trap cleanup TERM INT

# If any forwarder dies, exit so systemd restarts the container
wait -n
exit 1
