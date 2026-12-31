# The images and the checks of the scripts that put Daravel beside Laravel 8
# to 13 (laravel_matrix.sh, laravel_tables.sh), which source this file.
#
# Each laravel/laravel skeleton comes from Composer, on a PHP it supports.
# audit.block-insecure is off because Composer refuses every release of the
# end-of-life versions; these images only run these tests.

php_for() { case $1 in 8 | 9 | 10) echo 8.1 ;; 11 | 12) echo 8.2 ;; *) echo 8.3 ;; esac; }

image_for() { # major
  local image="daravel-interop-laravel-$1"
  timeout 900 docker build --network=host -q -t "$image" - >/dev/null <<DOCKER
FROM php:$(php_for "$1")-cli
RUN apt-get update -qq && apt-get install -qq -y git unzip >/dev/null
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer
RUN composer config --global audit.block-insecure false \
 && composer create-project laravel/laravel:^$1.0 /app --no-interaction --prefer-dist --no-scripts -q \
 && cd /app && (composer show laravel/sanctum >/dev/null 2>&1 || composer require laravel/sanctum --no-scripts -q) \
 && (composer require tymon/jwt-auth:^2.2 --no-scripts -q || true) \
 && cp /app/.env.example /app/.env
DOCKER
}

status=0
check() { # name expected actual
  if [[ "$3" == *"$2"* ]]; then
    echo "  PASS $1"
  else
    echo "  FAIL $1: expected [$2] in [$3]"
    status=1
  fi
}
field() { sed -E "s/.*\"$1\":\"?([^\",}]*)\"?.*/\1/"; }
