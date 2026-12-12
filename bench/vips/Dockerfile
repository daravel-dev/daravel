# libvips's command-line tools, for the external reference of
# bench/bin/medialibrary_bench.dart (scenario F): see bench/vips/run.sh.
FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libvips-tools time \
 && rm -rf /var/lib/apt/lists/*
COPY sets.sh /usr/local/bin/sets
