# What the Linux libraries for glibc are built in: the pinned Rust compiler
# on a system with glibc 2.28, the oldest one they are to load with. A
# library linked on a newer system asks for the symbols of that one.
# build.sh names both images by digest: a tag moves.
ARG RUST
ARG BASE
FROM ${RUST} AS rust

FROM ${BASE}
COPY --from=rust /usr/local/rustup /usr/local/rustup
COPY --from=rust /usr/local/cargo /usr/local/cargo
ENV RUSTUP_HOME=/usr/local/rustup PATH=/usr/local/cargo/bin:$PATH
