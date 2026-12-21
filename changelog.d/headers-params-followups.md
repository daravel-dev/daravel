### Fixed

- `RadixTree.lookup` gives an `accept` predicate a copy of the parameters for each candidate, so a predicate that keeps or changes the map no longer changes the parameters of the route that matched; the router keeps its own lookup without the copy (#943).
- `Headers.fromHttpHeaders` leaves out a name whose value list is empty, as dart:io does, so `has()` is false for it and an OPTIONS request with an empty `Access-Control-Request-Method` is not taken as a CORS preflight (#943).
