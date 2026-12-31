#!/usr/bin/env bash
# ci12.sh <engine> <direct|proxy> <us of work> <rounds> "<factor>:<clients>:<think ms> ..." "<name>=<commit> ...": storms of who comes once and who asks again, on
# several states in turns, against one worker on CPU 0; "proxy": through nginx on CPU 1, which keeps its connections.
set -euo pipefail
engine=$1 way=$2 us=$3 rounds=$4 loads=$5 states=$6 port=18471 at=18471
dart pub get > /dev/null; dart compile exe bench/zz_badai/mixed.dart -o /tmp/mixed | tail -1
for s in $states; do n=${s%%=*}
  git worktree add -q --detach "/tmp/w-$n" "${s#*=}"
  mkdir -p "/tmp/w-$n/bench/zz_badai" && cp bench/zz_badai/server.dart "/tmp/w-$n/bench/zz_badai/"
  (cd "/tmp/w-$n" && dart pub get > /dev/null && cd bench && dart build cli -t zz_badai/server.dart -o "/tmp/s-$n" | tail -1)
done
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; grep -m1 "model name" /proc/cpuinfo || lscpu | grep "Model name"; uname -r
if [ "$way" = proxy ]; then at=18472
  cat > /tmp/nginx.conf <<CONF
worker_processes 1; worker_rlimit_nofile 65536; daemon off; pid /tmp/nginx.pid; error_log /tmp/nginx.err warn;
events { worker_connections 30000; }
http { access_log off; client_body_temp_path /tmp/ngx-b; proxy_temp_path /tmp/ngx-p; fastcgi_temp_path /tmp/ngx-f; uwsgi_temp_path /tmp/ngx-u; scgi_temp_path /tmp/ngx-s;
  upstream app { server 127.0.0.1:$port; keepalive 256; }
  server { listen 127.0.0.1:$at backlog=4096; keepalive_requests 1000000; location / { proxy_pass http://app; proxy_http_version 1.1; proxy_set_header Connection ""; } } }
CONF
  nginx -v; taskset -c 1 nginx -c /tmp/nginx.conf > /tmp/nginx.out 2>&1 & sleep 1
  cat /tmp/nginx.out /tmp/nginx.err 2> /dev/null || true
fi
clients=1-3; [ "$way" = direct ] || clients=2-3
for round in $(seq 1 "$rounds"); do for load in $loads; do for s in $states; do n=${s%%=*}
  IFS=: read -r factor again think <<< "$load"
  env APP_ENV=production APP_KEY=base64:MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDE= APP_PORT=$port APP_ISOLATES=1 DB_DATABASE=:memory: \
    DARAVEL_ENGINE=$engine HTTP_NATIVE_BACKEND=core LOG_LEVEL=error taskset -c 0 "/tmp/s-$n/bundle/bin/server" > /tmp/server.log 2>&1 & p=$!
  for i in $(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2> /dev/null && break; sleep 0.1; done
  kill -0 $p || { cat /tmp/server.log; exit 1; }
  r=$(taskset -c $clients /tmp/mixed $at "$us" "$(awk "BEGIN{print int($factor * 1000000 / $us)}")" "$again" "$think" 7)
  m=$(awk '/VmHWM/{print int($2/1024)}' /proc/$p/status)
  echo "~ $n $engine $way $us $load $m $r"
  kill -TERM $p; wait $p 2> /dev/null || true; sleep 1
done; done; done
if [ "$way" = proxy ]; then sort /tmp/nginx.err | cut -c21- | sed 's/[0-9*#]\+/N/g' | sort | uniq -c | sort -rn | head -5; fi
