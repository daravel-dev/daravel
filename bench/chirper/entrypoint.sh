#!/bin/sh
# The deploy step, then the server: what the upstream apps' deploy and
# start commands do on Laravel Cloud.
set -e
/app/bin/dartisan migrate --force
exec /app/bin/server
