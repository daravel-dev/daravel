# Sourced by compare.sh and by bench/public.sh: the settings every Laravel
# container of the benchmark is started with, as `docker run` arguments.
#
# Given here rather than in an overlay .env (git-ignored, so a fresh clone
# or worktree had none and Octane failed to boot on
# MissingAppKeyException). The key is the bench's throwaway one, the same
# 32 bytes as Daravel's in bin/bench.dart, not a secret.
LARAVEL_BASE_ENV=(-e APP_NAME=Laravel -e APP_ENV=production -e APP_DEBUG=false
  -e "APP_KEY=base64:$(head -c 32 /dev/zero | tr '\0' '\7' | base64)"
  -e APP_URL=http://127.0.0.1 -e LOG_CHANNEL=stderr -e LOG_LEVEL=error
  -e DB_CONNECTION=sqlite -e DB_DATABASE=/data/bench.sqlite -e SESSION_DRIVER=array
  -e CACHE_STORE=array -e QUEUE_CONNECTION=sync -e BCRYPT_ROUNDS=10)
