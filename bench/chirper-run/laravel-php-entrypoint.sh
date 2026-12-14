#!/bin/sh
# The rest of the post's build command (with the run's environment), its
# deploy command (migrate), then Octane on FrankenPHP as Laravel Cloud's
# Octane runtime starts it. OCTANE_WORKERS reaches FrankenPHP through the
# app's config/octane.php (CADDY_SERVER_WORKER_COUNT).
set -e
cd /srv/app
php artisan config:cache
php artisan route:cache
php artisan migrate --force
exec php artisan octane:start --server=frankenphp --host=0.0.0.0 --port=8000
