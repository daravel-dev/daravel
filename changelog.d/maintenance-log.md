### Fixed

- A request that maintenance mode answers is not logged as `Unhandled exception while handling GET ...` any more: with `dartisan down` every request wrote an error with a stack trace. Reporters registered with `withExceptions` hear of it as before.
