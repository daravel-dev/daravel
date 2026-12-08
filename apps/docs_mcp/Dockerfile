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
RUN dart pub get \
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
COPY --from=build /app/build/server/bundle/ ./
COPY --from=build /app/build/dartisan/bundle/bin/dartisan ./bin/dartisan
COPY --from=build /app/build/dartisan/bundle/lib/libdartaotdartisan.so ./lib/
# The binaries stay root's; the server writes only under storage/.
RUN mkdir -p storage/logs && chown -R daravel storage
USER daravel
ENV APP_ENV=production APP_DEBUG=false APP_NAME="Daravel docs MCP" \
    APP_URL=https://mcp.daravel.dev APP_HOST=127.0.0.1 APP_PORT=8080 \
    DB_CONNECTION=sqlite DB_DATABASE=:memory: QUEUE_CONNECTION=memory HASH_CONCURRENCY=1 \
    LOG_STACK=json LOG_LEVEL=info HTTP_ACCESS_LOG=true \
    HTTP_MAX_BODY=65536 MCP_MAX_BODY=65536 DOCS_MCP_RATE_LIMIT=120
EXPOSE 8080
# Health: GET /up (liveness) and /up/ready (readiness). APP_KEY is required:
# `docker run --rm daravel-docs-mcp /app/bin/dartisan key:generate --show`.
CMD ["/app/bin/server"]
