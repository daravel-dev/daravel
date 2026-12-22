### Fixed

- `/up/ready` no longer fails now and then on a healthy cache that several servers share. The cache check named its key after the time alone, so servers, processes or isolates checked in the same microsecond (a load balancer asks them all at once) used one key, and one deleted it before another had read it: `Cache read-back mismatch.` An application saw a 503 of `/up/ready` for that one probe with `CACHE_STORE=database`, and with Redis on a server whose cache check had not passed yet; on any other server with Redis it was a warning and the status `degraded`.
- The local disk's `put` and `putStream` no longer share a temporary file when two writers of one file start in the same microsecond. One of them failed with a `PathNotFoundException`, or the file held parts of both.
