#!/bin/sh
# The post's deploy command (migrate), then its start command.
set -e
chirper-laravel-rust migrate --force
exec chirper-laravel-rust serve
