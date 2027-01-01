### Fixed

- `constantTimeEquals` compares the texts themselves and not their UTF-8: a lone surrogate no longer equals the replacement character `U+FFFD`.
