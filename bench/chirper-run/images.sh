# The images run.sh measures with and environment.sh reports, sourced by
# both. Each digest is that of the multi-platform index of its tag, so the
# same pin serves x64 and arm64; the images the apps are built from are
# pinned the same way, in the Dockerfiles.
# shellcheck shell=bash disable=SC2034
MYSQL_IMAGE=mysql:8.4.13@sha256:32e5836cf9530d670b55a27114f647c7d6bca27efacb87b47f83b41e7362c378
CADDY_IMAGE=caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
K6_IMAGE=grafana/k6:2.3.0@sha256:2dd4756ec6e14e62778916e1eb850108e4b499304c02df56760fa0bdb0fba0b8
