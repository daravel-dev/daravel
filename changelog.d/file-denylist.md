### Upgrade notes

- A logout with `CACHE_STORE=file` waits for the disk (`fsync`), some milliseconds on a slow one. While the server's user cannot read the cache directory, every request that carries a valid JWT gets 503. No new public name.

### Fixed

- The JWT denylist with `CACHE_STORE=file`: a revocation is on the disk before the logout returns (`fsync`), one whose file is damaged stays a revocation (401), and one whose file cannot be read (its permissions) is a 503. No other entry of the store changes.
