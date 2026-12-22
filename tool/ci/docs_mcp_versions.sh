#!/usr/bin/env bash
# The release guides the image of apps/docs_mcp offers next to main's: those
# of the three newest stable minors, each from its last patch.
#
#   docs_mcp_versions.sh               prints them, `1.29=v1.29.2` a line
#   docs_mcp_versions.sh <directory>   also writes <directory>/1.29/*.md and
#                                      <directory>/1.29/id/*.md, for
#                                      apps/docs_mcp/versions
#
# Reads the tags of the repository of the current directory, which need not
# be the checkout this file is in. A repository without a stable tag (a
# shallow checkout) is an error: the image would lose its versions silently.
set -euo pipefail
versions=$(git tag -l 'v*' | awk '/^v[0-9]+\.[0-9]+\.[0-9]+$/' | sort -V | awk -F'[v.]' '
  { line = $2 "." $3; if (!(line in last)) order[++n] = line; last[line] = $0 }
  END { for (i = n > 3 ? n - 2 : 1; i <= n; i++) print order[i] "=" last[order[i]] }')
if [ -z "$versions" ]; then
  echo "No stable version tag in $PWD: fetch the tags first." >&2
  exit 1
fi
if [ $# -gt 0 ]; then
  for version in $versions; do
    mkdir -p "$1/${version%%=*}"
    git archive "${version#*=}" docs/guide | tar -x -C "$1/${version%%=*}" --strip-components=2
  done
fi
echo "$versions"
