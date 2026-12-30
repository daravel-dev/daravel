### Upgrade notes

- `daravel_redis`: boot warns when `CACHE_STORE=redis` and `QUEUE_CONNECTION=redis` share a database (`REDIS_CACHE_DB` equal to `REDIS_DB`, or a cluster) and the names of the queue's keys begin with `CACHE_PREFIX` (an empty one, or `daravel`): `cache:clear` deletes the queued jobs there. Set another `CACHE_PREFIX` or database.
- `daravel_redis`: `WAIT` and `WAITAOF` sent by themselves with `command` throw an `UnsupportedError`, as they do in a pipeline of a cluster client and as the first command of any pipeline. Send them behind the write in one `pipeline`, or both on a connection from `dedicated`.
- `daravel_redis`: a write with tags (`put`, `forever`, `increment`, `decrement`) sends one command more for each tag, and an `increment` or `decrement` a `PTTL`, in the round trips there were (in a cluster, one round trip more unless a hash tag in the prefix keeps the keys together); a tag flush deletes its keys twice, before and after it takes them off the lists.
- `daravel_redis`: a cluster client whose nodes all answer `CLUSTER SLOTS` without any slot throws a `RedisUnavailableException` (`CLUSTERDOWN`) from `cache:clear` and everything else that goes to all masters, where it did nothing and said that it was done.
- `daravel_redis`: `Redis.throttle(...).every(...)` and `Redis.funnel(...).releaseAfter(...)` count a part of a second as a whole one: `every` of 1.5 seconds is a window of 2 seconds, where it was 1, and one of less than a second is a window of 1 second, where nothing was limited.
- `daravel_redis`: an event stream (`Redis.events`) whose key cannot be read (`WRONGTYPE`, `NOPERM`) ends after its error, where it stayed open without ever another event.

### Fixed

- `daravel_redis`: with `COMPAT_LARAVEL_VERSION=10` or lower, `cache:clear` deleted every key that begins with `CACHE_PREFIX`, without the `:` that the cache's keys have behind it: with the prefix `dar` the queue (`daravel:queue:…`) in the same database as well.
- `daravel_redis`: `WAIT` and `WAITAOF` sent with `command` went on a connection of their own, where Redis answers for no write at all: `1` replica had a write that none had received.
- `daravel_redis`: `QUEUE_REDIS_ENGINE=stream`: a job whose worker died is taken over also when ten or more older jobs still run. `XAUTOCLAIM` looks at ten entries a call, and each pop began at the first.
- `daravel_redis`: a script or function that answers an error of its own beginning with `READONLY`, `MASTERDOWN`, `MOVED`, `ASK` or `TRYAGAIN` is not sent again: it had run, with its writes. Only the server's own sentences, from the first word to the last, mean that it did not.
- `daravel_redis`: a value written with a tag while that tag was being flushed could stay where no later flush found it, and one written for ever beside a `put` with a `ttl` lost its place on the tag's list when that `ttl` was over.
- `daravel_redis`: a cluster node that knows no slots is no longer taken at its word: the next one is asked, and a slot map that is known stays. Clearing the cache there said that it was done and had deleted nothing, and `CACHE_STORE=tiered` took itself for informed of every write.
- `daravel_redis`: `Redis.throttle` with a period under a second limited nothing (`EXPIRE` of 0 deletes the counter), and one of 1.5 seconds was one of 1.
- `daravel_redis`: server-sent events (`Redis.events`) go on after their stream has moved to another cluster master, from the last event sent; they stopped for good with the first `MOVED`. While the slot is on its way (`ASK`) they come from the master it goes to. After a failover the slot map is read again for them.
- `daravel_redis`: a delayed job that is due before all others wakes a waiting worker, which then waits until it is due; so does one released with a delay. Whoever takes a job while others have a delay, or when several were due at once, wakes another worker for the next. A worker that already waited slept on for its whole `--sleep`.
- `daravel_redis`: `increment` or `decrement` of a tagged counter that had expired made one that never expires, and that no flush of its tag found once `cache:prune-stale-tags` had run.
- `daravel_redis`: closing the client, and `RedisSubscription.cancel`, no longer wait for ever for a listener of its messages that is paused.
- `daravel_redis`: a `RedisBroadcastRelay` closed while it starts leaves no subscription, no heartbeat and no timer behind, and two starts at once are one.
- `daravel_redis`: `HORIZON_STORE=redis`: a monitored tag lets go of jobs older than its retention also while new ones come, and its count is that of the jobs it can list; the list of a busy tag grew for ever.
- `daravel_redis`: the counter of a sliding rate limit keeps two windows; one that was hit at intervals longer than a window, and shorter than two, grew by a field every few hits for as long as it was used, and one whose window was made longer kept those of the shorter one.
- `daravel_redis`: `CACHE_STORE=tiered` on a cluster hears of the writes on a master that joined later, within five seconds; until then they stayed unseen there for up to `REDIS_TIERED_TTL`. Each isolate asks for the slot map every five seconds for that.
