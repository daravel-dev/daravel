# Laravel Go (go.laravel.com, the version app/go.mod and app/go.sum pin) with
# the benchmark endpoints of bench/lib/bench_app.dart. The application is
# Laravel Go's skeleton (github.com/laravel/go) without its front end, kept
# whole in app/, so the build needs neither the Laravel CLI nor Node.js.
FROM golang:1.27.4-alpine3.23@sha256:f70850ef6ce341e8b6427f677049145d63c0b7ce002d4d7e3d464828b1b96dcd AS build

WORKDIR /src
COPY app/go.mod app/go.sum ./
RUN go mod download
COPY app/ ./
# The build command of Laravel Go's deployment guide, without flags. This
# image has no C compiler, so the binary is static.
RUN go build -o app .

FROM alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2

WORKDIR /srv/app
COPY --from=build /src/app ./app
COPY entrypoint.sh /usr/local/bin/bench-entrypoint
RUN chmod +x /usr/local/bin/bench-entrypoint

ENTRYPOINT ["bench-entrypoint"]
