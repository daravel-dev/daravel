# Laravel PHP's Chirper (upstream laravel-php/ at the pinned commit, laid
# out by fetch.sh): Laravel 13 on PHP 8.5, served by Octane on FrankenPHP,
# installed with the post's Cloud build command (config:cache and
# route:cache run when the container starts, with its environment).
FROM dunglas/frankenphp:1.14.1-php8.5-trixie@sha256:94e4b93b374810913d093166f516a04622bb93129808e6fa7ebbe1f20a2e6a7b

RUN install-php-extensions pcntl pdo_mysql zip @composer-2.11.4
RUN cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"
WORKDIR /srv/app
COPY . .
RUN mkdir -p storage/framework/cache/data storage/framework/sessions \
      storage/framework/views storage/logs bootstrap/cache \
 && composer install --no-dev --prefer-dist --optimize-autoloader --no-interaction
COPY chirper-entrypoint.sh /usr/local/bin/chirper-entrypoint
RUN chmod +x /usr/local/bin/chirper-entrypoint
ENTRYPOINT ["chirper-entrypoint"]
