### Changed

- A POST with a JSON body costs the framework less before it reaches the handler, and what it answers is the same: a small validated one takes about 8 % fewer instructions on `dart:io` and 14 % fewer on relic, on top of what every request saves. Its method override is found without waiting when there is no form to read, its content type and length are read once, its JSON is read in one pass over the bytes, which counts the nesting as well, and what follows the handler waits for it once instead of once per layer.

### Upgrade notes

- `ServerTransportExchange.written` is new, for the author of a transport: `respond` returns it when the answer is written already, and the engine then does not wait for it.
