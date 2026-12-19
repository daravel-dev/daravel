# Laravel Rust's Chirper (upstream laravel-rust/ at the pinned commit, laid
# out by fetch.sh), built with the post's Cloud build command. The image's
# Rust is the one rust-toolchain.toml names (1.99.1).
FROM rust:1.99.1-slim-trixie@sha256:f6c4a35d21dbb3c89d7a8d056c193e94fc09037f2b58dd858b09c39a47dd02d7 AS build
WORKDIR /src
COPY . .
RUN cargo build --release --locked

FROM debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
COPY --from=build /src/target/release/chirper-laravel-rust /usr/local/bin/chirper-laravel-rust
COPY chirper-entrypoint.sh /usr/local/bin/chirper-entrypoint
RUN chmod +x /usr/local/bin/chirper-entrypoint
WORKDIR /srv/app
ENTRYPOINT ["chirper-entrypoint"]
