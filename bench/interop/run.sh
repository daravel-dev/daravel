#!/usr/bin/env bash
# Daravel's Pusher protocol against the real clients and servers (Linux and
# Docker; network access for npm and Composer):
#
#   bash bench/interop/run.sh
#   ISOLATES=4 bash bench/interop/run.sh   # Daravel with four worker isolates
#
# A. laravel-echo and pusher-js (npm) against Daravel: public, private
#    (/broadcasting/auth), toOthers, whispers, presence, notifications and
#    a refused authorization.
# B. Laravel 12 with BROADCAST_CONNECTION=reverb (pusher-php-server)
#    broadcasts through Daravel and reads its channels API.
# C. Daravel with BROADCAST_CONNECTION=reverb broadcasts through Laravel
#    Reverb, and Echo, connected to Reverb, receives it.
# A2, C2. daravel_reverb_client (Dart, interop/echo_dart_test.dart): the
#    scenarios of A against Daravel, and against Laravel Reverb with the
#    Daravel application of C authorizing and publishing.
# D. Two Daravel servers with REVERB_SCALING_ENABLED (one database): Echo
#    connected to one receives an event published on the other.
# E. Limits: the third connection over REVERB_APP_MAX_CONNECTIONS=2 gets
#    4004, the sixth message over the rate limit 4301; 50 clients of a server
#    stopped with REVERB_DRAIN_SPREAD=2s lose it over more than a second.
# F. A WebSocket server of its own (Application.serveBroadcastingOnly, what
#    `dartisan reverb:start` serves): Echo connects to it and authorizes
#    against the HTTP application, which publishes through its HTTP API
#    (BROADCAST_CONNECTION=reverb); application routes answer 404 on it.
#
# Laravel comes from bench/laravel/Dockerfile, plus pusher/pusher-php-server
# and laravel/reverb.
set -uo pipefail

WORK=${WORK:-$HOME/daravel-bench}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
HERE="$REPO/bench/interop"
KEYS=(-e REVERB_APP_ID=app1 -e REVERB_APP_KEY=key1 -e REVERB_APP_SECRET=secret1
  -e REVERB_ENCRYPTION_MASTER_KEY_BASE64=KioqKioqKioqKioqKioqKioqKioqKioqKioqKioqKio=)

# A copy of the working tree, so the container's `pub get` never touches
# the checkout's .dart_tool; its files are root's, so a container removes it.
# $WORK is made first: a bind mount of a missing directory creates it as
# root, and the mkdir below then fails.
mkdir -p "$WORK"
docker run --rm -v "$WORK:/w" dart:stable rm -rf /w/src >/dev/null
mkdir -p "$WORK/src" "$WORK/pub-cache" "$WORK/npm"
tar -C "$REPO" --exclude=.git --exclude=.dart_tool --exclude=build \
  --exclude='docs/reviews' --exclude='docs/external-reviews' -cf - . |
  tar -C "$WORK/src" -xf -

docker build --network=host -q -t daravel-bench-laravel "$REPO/bench/laravel" >/dev/null
docker build --network=host -q -t daravel-interop-laravel - >/dev/null <<'DOCKER'
FROM daravel-bench-laravel
RUN composer require pusher/pusher-php-server laravel/reverb --no-interaction -q
DOCKER

daravel() { # name port extra-env...
  local name=$1 port=$2
  shift 2
  docker rm -f "$name" >/dev/null 2>&1
  docker run -d --name "$name" --network host -v "$WORK/src:/src" \
    -v "$WORK/pub-cache:/root/.pub-cache" -w /src/bench -e APP_ENV=local \
    -e APP_HOST=127.0.0.1 -e APP_PORT="$port" -e DB_DATABASE=/tmp/interop.sqlite \
    -e APP_ISOLATES="${ISOLATES:-1}" \
    -e APP_KEY="base64:$(printf 'interop-key-%020d' 1 | base64)" -e LOG_LEVEL=warning \
    "${KEYS[@]}" "$@" dart:stable \
    sh -c 'dart pub get >/dev/null 2>&1; dart run bin/interop_server.dart' >/dev/null
  for _ in $(seq 1 120); do
    curl -sf "http://127.0.0.1:$port/up" >/dev/null && return 0
    sleep 1
  done
  echo "$name did not start"
  docker logs "$name" | tail -20
  return 1
}

echo_client() { # env... (runs echo_test.mjs)
  docker run --rm --network host -v "$WORK/npm:/work" -v "$HERE:/test:ro" -w /work \
    "$@" node:22-alpine sh -c '
      [ -d node_modules/laravel-echo ] || npm install --silent laravel-echo pusher-js >/dev/null 2>&1
      cp /test/echo_test.mjs . && node echo_test.mjs'
}

dart_client() { # env... (runs echo_dart_test.dart: daravel_reverb_client)
  docker run --rm --network host -v "$WORK/src:/src" -v "$WORK/pub-cache:/root/.pub-cache" \
    -w /src/bench "$@" dart:stable sh -c 'dart pub get >/dev/null 2>&1; dart run interop/echo_dart_test.dart'
}

listener() { # port event output: waits until subscribed
  echo_client -e PORT="$1" -e KEY=key1 -e MODE=listen -e EVENT="$2" >"$3" 2>&1 &
  for _ in $(seq 1 120); do
    grep -q READY "$3" && return 0
    sleep 1
  done
  cat "$3"
  return 1
}

cleanup() { docker rm -f daravel-interop daravel-to-reverb reverb-interop daravel-scale-a daravel-scale-b \
  daravel-limits daravel-drain daravel-drain-clients >/dev/null 2>&1; }
trap cleanup EXIT
status=0

echo "== A: Laravel Echo and pusher-js against Daravel"
daravel daravel-interop 18700 || exit 1
echo_client -e PORT=18700 -e KEY=key1 || status=1

echo "== A2: daravel_reverb_client (Dart) against Daravel"
dart_client -e PORT=18700 -e KEY=key1 || status=1

echo "== B: Laravel broadcasts through Daravel"
listener 18700 .FromLaravel "$WORK/b.out" || exit 1
docker run --rm --network host --entrypoint php "${KEYS[@]}" -e BROADCAST_CONNECTION=reverb \
  -e REVERB_HOST=127.0.0.1 -e REVERB_PORT=18700 -e REVERB_SCHEME=http daravel-interop-laravel \
  artisan tinker --execute='
    $pusher = Broadcast::connection("reverb")->getPusher();
    echo "channels: ", json_encode($pusher->getChannels()), "\n";
    echo "news: ", json_encode($pusher->getChannelInfo("news", ["info" => "subscription_count"])), "\n";
    Broadcast::connection("reverb")->broadcast(["news"], "FromLaravel", ["from" => "Laravel ".app()->version()]);'
wait
cat "$WORK/b.out"
grep -q "1 passed, 0 failed" "$WORK/b.out" || status=1

echo "== C: Daravel broadcasts through Laravel Reverb"
docker run -d --name reverb-interop --network host --entrypoint php "${KEYS[@]}" \
  daravel-interop-laravel artisan reverb:start --host=127.0.0.1 --port=18800 >/dev/null
daravel daravel-to-reverb 18701 -e BROADCAST_CONNECTION=reverb -e REVERB_HOST=127.0.0.1 \
  -e REVERB_PORT=18800 -e REVERB_SCHEME=http || exit 1
listener 18800 .published "$WORK/c.out" || exit 1
curl -s -o /dev/null -X POST http://127.0.0.1:18701/api/publish
wait
cat "$WORK/c.out"
grep -q "1 passed, 0 failed" "$WORK/c.out" || status=1

echo "== C2: daravel_reverb_client (Dart) against Laravel Reverb (the Daravel app authorizes and publishes)"
dart_client -e PORT=18800 -e KEY=key1 -e API=http://127.0.0.1:18701 || status=1

echo "== D: two Daravel servers, one database (REVERB_SCALING_ENABLED)"
SCALE=(-e REVERB_SCALING_ENABLED=true -e DB_DATABASE=/src/build-scale.sqlite)
docker run --rm -v "$WORK/src:/src" dart:stable rm -f /src/build-scale.sqlite >/dev/null
daravel daravel-scale-a 18702 "${SCALE[@]}" -e MIGRATE=true -e REVERB_SERVER_ID=a || exit 1
daravel daravel-scale-b 18703 "${SCALE[@]}" -e REVERB_SERVER_ID=b || exit 1
listener 18703 .published "$WORK/d.out" || exit 1
curl -s -o /dev/null -X POST http://127.0.0.1:18702/api/publish
wait
cat "$WORK/d.out"
grep -q "1 passed, 0 failed" "$WORK/d.out" || status=1

echo "== E: limits (4004 quota, 4301 rate limit) and a spread drain"
daravel daravel-limits 18704 -e REVERB_APP_MAX_CONNECTIONS=2 \
  -e REVERB_APP_RATE_LIMITING_ENABLED=true -e REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS=5 || exit 1
echo_client -e PORT=18704 -e KEY=key1 -e MODE=limits || status=1
daravel daravel-drain 18705 -e REVERB_DRAIN_SPREAD=2s || exit 1
docker rm -f daravel-drain-clients >/dev/null 2>&1
docker run -d --name daravel-drain-clients --network host -v "$WORK/npm:/work" \
  -v "$HERE:/test:ro" -w /work -e PORT=18705 -e KEY=key1 -e MODE=drain -e COUNT=50 \
  node:22-alpine sh -c 'cp /test/echo_test.mjs . && node echo_test.mjs' >/dev/null
for _ in $(seq 1 60); do
  docker logs daravel-drain-clients 2>&1 | grep -q READY && break
  sleep 1
done
# SIGTERM to the server's VM (the container's shell does not pass it on).
docker exec daravel-drain sh -c 'for p in /proc/[0-9]*; do
  grep -q interop_server "$p/cmdline" 2>/dev/null && kill -TERM "${p#/proc/}"; done'
docker wait daravel-drain-clients >/dev/null
docker logs daravel-drain-clients | tee "$WORK/e.out"
grep -q "1 passed, 0 failed" "$WORK/e.out" || status=1


echo "== F: a separate WebSocket server (reverb:start): Echo on it, the HTTP app publishing to it"
daravel daravel-ws 18720 -e BROADCASTING_ONLY=true || exit 1
daravel daravel-http 18721 -e BROADCAST_CONNECTION=reverb -e REVERB_HOST=127.0.0.1 \
  -e REVERB_PORT=18720 -e REVERB_SCHEME=http || exit 1
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:18720/api/publish)" = "404" ] ||
  { echo "the WebSocket server answered an application route"; status=1; }
echo_client -e PORT=18720 -e KEY=key1 -e API=http://127.0.0.1:18721 || status=1
[ $status -eq 0 ] && echo "All interop scenarios passed." || echo "Some interop scenarios failed."
exit $status
