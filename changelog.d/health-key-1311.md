### Fixed

- `/up/ready` no longer fails now and then on a healthy cache that several servers share. The cache check named its key after the time alone, so servers, processes or isolates checked in the same microsecond (a load balancer asks them all at once) used one key, and one deleted it before another had read it: `Cache read-back mismatch.` `/up/ready` then answered 503 for that one probe.
- The local disk's `put` and `putStream` no longer share a temporary file when two writers of one file start in the same microsecond. One of them failed with a `PathNotFoundException`, or the file held parts of both.
