# Daravel's Chirper (bench/chirper) as the Dockerfile `dartisan new` writes
# builds it: the server and dartisan AOT, on the pinned Dart image, with
# the exact package versions of pubspec.lock (--enforce-lockfile).
FROM dart:3.14.2@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591 AS build
WORKDIR /app
COPY pubspec.yaml pubspec.lock ./
RUN dart pub get --enforce-lockfile
COPY . .
RUN dart pub get --offline --enforce-lockfile \
 && dart build cli -t bin/server.dart -o build/server \
 && dart build cli -t bin/dartisan.dart -o build/dartisan

FROM debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN useradd --system --home /app daravel
WORKDIR /app
COPY --from=build /app/build/server/bundle/ ./
COPY --from=build /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
COPY entrypoint.sh /usr/local/bin/chirper-entrypoint
RUN chmod +x /usr/local/bin/chirper-entrypoint \
 && mkdir -p storage/logs storage/app database && chown -R daravel /app
USER daravel
# The generated Dockerfile's settings; nothing else is tuned: one HTTP
# isolate (APP_ISOLATES defaults to 1) and the default pool of 10
# connections (DB_POOL_SIZE) per isolate.
ENV APP_ENV=production APP_DEBUG=false APP_HOST=0.0.0.0 PORT=8080 \
    LOG_STACK=json
EXPOSE 8080
ENTRYPOINT ["chirper-entrypoint"]
