#!/usr/bin/env bash
# servers.sh <folder>: PostgreSQL and Valkey for a run of chaos.dart, without
# root and without Docker: the packages of this Debian, unpacked into <folder>.
# The run kills, stops and starts them as processes of its own, which it could
# not do to a server in another container. Prints the folders of the programs.
set -euo pipefail
root=$1
if [ ! -f "$root/ready" ]; then
  mkdir -p "$root/apt/state/lists/partial" "$root/apt/cache/archives/partial" "$root/files"
  apt=(apt-get -qq -o Debug::NoLocking=1 -o "Dir::State::lists=$root/apt/state/lists" -o "Dir::Cache=$root/apt/cache" -o APT::Sandbox::User=)
  "${apt[@]}" update >&2
  "${apt[@]}" --no-install-recommends -y -d install postgresql valkey-server >&2
  for deb in "$root"/apt/cache/archives/*.deb; do dpkg-deb -x "$deb" "$root/files"; done
  rm -rf "$root/apt"
  touch "$root/ready"
fi
echo "$root"/files/usr/lib/postgresql/*/bin "$root/files/usr/bin" "$root/files/usr/lib/$(uname -m)-linux-gnu"
