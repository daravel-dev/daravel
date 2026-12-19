# Laravel Rust 0.2.0 (https://github.com/laravel/rust-framework) with the
# benchmark endpoints of bench/lib/bench_app.dart. Every version is pinned:
# the images by tag and digest, the framework by `=0.2.0` in Cargo.toml and
# every crate by Cargo.lock (`--locked` refuses to build with another).
FROM rust:1.99.1-slim-trixie@sha256:f6c4a35d21dbb3c89d7a8d056c193e94fc09037f2b58dd858b09c39a47dd02d7 AS build

WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src src
# The release profile of a new application: Cargo's own, nothing added.
RUN cargo build --release --locked

FROM debian:trixie-20261123-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

COPY --from=build /src/target/release/bench-laravel-rust /usr/local/bin/bench-laravel-rust
COPY entrypoint.sh /usr/local/bin/bench-entrypoint
RUN chmod +x /usr/local/bin/bench-entrypoint
# The framework looks for `public`, `storage` and `resources` where it
# starts; this application has none of them.
WORKDIR /srv/app

ENTRYPOINT ["bench-entrypoint"]
