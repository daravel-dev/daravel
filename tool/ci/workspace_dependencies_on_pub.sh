#!/usr/bin/env bash
# Run in a package's directory before it is published
# (tool/ci/pub_publish.sh): fails unless every workspace package this one
# depends on is on pub.dev at this package's version.
#
# pub.dev analyses a package as soon as it is published, and nobody can
# resolve one whose dependencies are not there (CONTRIBUTING.md). The
# workflow skips a package that is not on pub.dev at all, because its first
# publish is manual: without this, a released package that depends on such
# a one would be published before it.
#
# Only `dependencies:` count: pub.dev does not resolve dev dependencies,
# and a dependency that is no directory beside this one is not of the
# workspace. Any answer but 200 fails, an outage of pub.dev too: re-run the
# workflow (CONTRIBUTING.md, "If a release's publish.yml run fails").
set -euo pipefail
host="${PUB_HOSTED_URL:-https://pub.dev}"
package=$(basename "$PWD")
version=$(awk '$1 == "version:" { print $2; exit }' pubspec.yaml)
if [ -z "${version}" ]; then
  echo "::error::${package}: no version in pubspec.yaml"
  exit 1
fi
missing=""
for dependency in $(awk '
  /^[a-z_]+:/ { section = $1 }
  section == "dependencies:" && /^  [a-z0-9_]+:/ { sub(":.*", "", $1); print $1 }
' pubspec.yaml); do
  [ -f "../${dependency}/pubspec.yaml" ] || continue
  status=$(curl -s -o /dev/null -w '%{http_code}' \
    "${host}/api/packages/${dependency}/versions/${version}" || true)
  if [ "${status}" != "200" ]; then
    missing="${missing} ${dependency}"
  fi
done
if [ -n "${missing}" ]; then
  echo "::error::${package} ${version} is not published: not on pub.dev at ${version}:${missing}. A package that was never on pub.dev is published by hand first (CONTRIBUTING.md); then re-run this workflow."
  exit 1
fi
