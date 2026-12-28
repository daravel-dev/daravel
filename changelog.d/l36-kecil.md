### Changed

- `JwksVerifier`: after the provider changed its keys, a token with the new key is refused for about 10 seconds at most once the provider serves that key, no longer for up to a minute, whatever tokens with made-up key names arrive meanwhile (issue #1029).

### Upgrade notes

- `JwksVerifier` can ask the provider for its keys more often: for tokens whose `kid` is not among the keys held, up to 6 times a minute in each isolate and application container, at least 10 seconds after the last fetch, where it was once a minute. The gap is a sixth of `refetchInterval`, but not under 5 seconds; with `refetchInterval: const Duration(minutes: 6)` it is a minute.
