# syntax=docker/dockerfile:1
# The public MCP server of the Daravel guide. It is part of the Daravel pub
# workspace, so build it from the repository root:
#   docker build -f apps/docs_mcp/Dockerfile -t daravel-docs-mcp .
# and run it next to cloudflared on the host network, so the proxy it
# trusts is 127.0.0.1:
#   docker run --network host -e APP_KEY=base64:... daravel-docs-mcp
# The SDK the repository is tested with (pubspec: ^3.14.0).
FROM dart:3.14.2 AS build
WORKDIR /repo
COPY . .
# Dart 3.14.2's build cli does not forward -D. Only allow SHA and
# ISO timestamp characters in the Dart literals.
ARG DARAVEL_REVISION
ARG DARAVEL_BUILT_AT
RUN case "$DARAVEL_REVISION" in *[!0-9a-fA-F]*) exit 1;; esac \
 && case "$DARAVEL_BUILT_AT" in *[!0-9TZ:_.+-]*) exit 1;; esac \
 && printf 'const buildInfo = (revision: "%s", builtAt: "%s");\n' \
      "$DARAVEL_REVISION" "$DARAVEL_BUILT_AT" > apps/docs_mcp/lib/build_info.dart \
 && mkdir -p apps/docs_mcp/versions \
 && dart pub get \
 && cd apps/docs_mcp \
 && dart build cli -t bin/server.dart -o build/server \
 && dart build cli -t bin/dartisan.dart -o build/dartisan \
 && mkdir -p /app \
 && cp -r build /app/build

FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --home /app daravel
WORKDIR /app
# bin/server and bin/dartisan share the bundled lib/ (SQLite); each loads
# its own compiled program from lib/libdartaot<name>.so.
COPY --from=build /repo/apps/docs_mcp/versions/ ./versions/
COPY --from=build /app/build/server/bundle/ ./
COPY --from=build /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
# The binaries stay root's; the server writes only under storage/.
RUN mkdir -p storage/logs && chown -R daravel storage
USER daravel
ENV APP_ENV=production APP_DEBUG=false APP_NAME="Daravel docs MCP" \
    APP_URL=https://mcp.daravel.dev APP_HOST=127.0.0.1 APP_PORT=8080 \
    DB_CONNECTION=sqlite DB_DATABASE=:memory: QUEUE_CONNECTION=memory HASH_CONCURRENCY=1 \
    DOCS_MCP_VERSIONS_DIR=/app/versions \
    LOG_STACK=json LOG_LEVEL=info HTTP_ACCESS_LOG=true \
    HTTP_MAX_BODY=65536 MCP_MAX_BODY=65536 DOCS_MCP_RATE_LIMIT=120
EXPOSE 8080
# Health: GET /up (liveness) and /up/ready (readiness). APP_KEY is required:
# `docker run --rm daravel-docs-mcp /app/bin/dartisan key:generate --show`.
CMD ["/app/bin/server"]
