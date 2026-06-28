#!/usr/bin/env bash
set -euo pipefail

REPO_URL=$1
BRANCH=$2

if [ -z "$REPO_URL" ] || [ -z "$BRANCH" ]; then
  echo "Usage: $0 <repository-url> <branch>"
  exit 1
fi

CLONE="$(mktemp -d)"
trap 'rm -rf "$CLONE"' EXIT
cd "$CLONE"

git clone --branch "$BRANCH" --depth 1 "$REPO_URL.git" "$CLONE"
# Git 2.49+
# git clone --revision "$BRANCH" --depth 1 "$REPO_URL.git" "$CLONE"

cp -f "$CLONE"/misc/motd /etc/motd
cp -f "$CLONE"/misc/bws-driver /usr/local/bin/

rsync --recursive "$CLONE"/root/ /root/
rsync --recursive "$CLONE"/skel/ /etc/skel/
rsync --recursive "$CLONE"/just/ /usr/local/share/just/
rsync --recursive "$CLONE"/templates/ /etc/containers/systemd/users/
