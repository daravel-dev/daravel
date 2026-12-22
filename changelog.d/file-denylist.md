### Upgrade notes

- A logout with `CACHE_STORE=file` waits for the disk (`fsync`), some milliseconds on a slow one. No new public name.

### Fixed

- The JWT denylist with `CACHE_STORE=file`: a revocation is on the disk before the logout returns (`fsync`), and one whose file is damaged stays a revocation (401). One whose file cannot be read (its permissions) is a 503, as before. No other entry of the store changes.
