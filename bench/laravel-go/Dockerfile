# Laravel Go (go.laravel.com, the version app/go.mod and app/go.sum pin) with
# the benchmark endpoints of bench/lib/bench_app.dart. The application is
# Laravel Go's skeleton (github.com/laravel/go) without its front end, kept
# whole in app/, so the build needs neither the Laravel CLI nor Node.js.
FROM golang:1.27.4-alpine3.23 AS build

WORKDIR /src
COPY app/go.mod app/go.sum ./
RUN go mod download
COPY app/ ./
# The build command of Laravel Go's deployment guide, without flags. This
# image has no C compiler, so the binary is static.
RUN go build -o app .

FROM alpine:3.23.8

WORKDIR /srv/app
COPY --from=build /src/app ./app
COPY entrypoint.sh /usr/local/bin/bench-entrypoint
RUN chmod +x /usr/local/bin/bench-entrypoint

ENTRYPOINT ["bench-entrypoint"]
