# Daravel's Chirper (bench/chirper) as the Dockerfile `dartisan new` writes
# builds it: the server and dartisan AOT on Dart's image, on Debian's slim
# one. Different from it: both images are pinned, by the digest of their
# multi-platform index, the packages are the ones of pubspec.lock
# (--enforce-lockfile), and ca-certificates is left out, whose version
# nothing pins and which nothing here reads.
FROM dart:3.14.5@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef AS build
WORKDIR /app
COPY pubspec.yaml pubspec.lock ./
RUN dart pub get --enforce-lockfile
COPY . .
RUN dart pub get --offline --enforce-lockfile \
 && dart build cli -t bin/server.dart -o build/server \
 && dart build cli -t bin/dartisan.dart -o build/dartisan

FROM debian:bookworm-20261218-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN useradd --system --home /app daravel
WORKDIR /app
# bin/server and bin/dartisan share the bundled lib/ (SQLite and the native
# engine); each loads its own compiled program from lib/libdartaot<name>.so.
COPY --from=build /app/build/server/bundle/ ./
COPY --from=build /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
COPY entrypoint.sh /usr/local/bin/chirper-entrypoint
RUN chmod +x /usr/local/bin/chirper-entrypoint \
 && mkdir -p storage/logs storage/app database && chown -R daravel /app
USER daravel
# The generated Dockerfile's settings; nothing else is tuned. On one core
# that is one HTTP isolate (APP_ISOLATES is auto) with a pool of 10
# connections (DB_POOL_SIZE), and load shedding at 500 ms
# (HTTP_MAX_QUEUE_DELAY in production). DARAVEL_ENGINE=native at `docker run`
# serves with the native engine, nothing with dart:io.
ENV APP_ENV=production APP_DEBUG=false APP_HOST=0.0.0.0 PORT=8080 \
    LOG_STACK=json
EXPOSE 8080
ENTRYPOINT ["chirper-entrypoint"]
