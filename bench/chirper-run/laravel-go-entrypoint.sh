#!/bin/sh
# The post's deploy command (migrate), then its start command.
set -e
cd /srv/app
./app migrate --force
exec ./app
