# Laravel Go's Chirper (upstream laravel-go/ at the pinned commit, laid out
# by fetch.sh), built with the post's Cloud build command.
FROM golang:1.27.4-alpine3.23@sha256:f70850ef6ce341e8b6427f677049145d63c0b7ce002d4d7e3d464828b1b96dcd AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -mod=readonly -trimpath -ldflags="-s -w" -o app .

FROM alpine:3.23.8@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
WORKDIR /srv/app
COPY --from=build /src/app ./app
COPY chirper-entrypoint.sh /usr/local/bin/chirper-entrypoint
RUN chmod +x /usr/local/bin/chirper-entrypoint
ENTRYPOINT ["chirper-entrypoint"]
