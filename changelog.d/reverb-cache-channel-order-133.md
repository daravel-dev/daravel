### Fixed

- Cache channels (`cache-...`): events published while a client subscribes reach it once each and in their order. With A and B published meanwhile it got B, A, B: the last event first, then everything that had waited.
