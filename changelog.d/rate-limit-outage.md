### Changed

- While the store of the rate limits cannot count (Redis or the database behind `CACHE_LIMITER` is down, or the coordinator does not answer in time), the server counts by itself instead of not at all: with `CACHE_LIMITER` in the coordinator, for all its isolates, and without the coordinator in each isolate. `Limit.perMinute(5)` is then 5 per minute on each server, or in each of its processes with `APP_PROCESSES` above 1. The shared counts go on where they were once the store is back. `Limit.failsClosed()` refuses every attempt during an outage, as before.

### Upgrade notes

- Breaking: a client over its limit gets the 429 during an outage of the limiter's store too. `slidingWindow()` and `gcra()` limits are counted in fixed windows meanwhile, as on every store that does not know them.
- New public names: `CacheRateLimitStore(fallback:)`, `RateLimitResult.asDegraded`.
