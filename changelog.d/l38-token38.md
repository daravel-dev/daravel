### Changed

- A request with a bearer token, a rate limit and a cached value costs the framework about 28 % fewer processor instructions, one with only a rate limit 26 to 30 % fewer (counted with a user and a token in SQLite, with and without the native engine), and both about a third less memory for each request. In a server of one isolate the limiter counts and the `process` cache finds a value without a message to the coordinator and the wait for it; the row of a token is asked for by a statement that is compiled once; what the request keeps of a guard is one small object; the secret of a token and the key of a limit are hashed without a copy. When a token, its abilities or its user change, the next request sees it, as before: nothing of either is kept from one request to the next.

### Fixed

- `constantTimeEquals` compares the texts themselves and not their UTF-8: a lone surrogate no longer equals the replacement character `U+FFFD`.
