### Changed

- A POST with a JSON body costs the framework less before it reaches the handler, and what it answers is the same: a small validated one takes 19 % fewer instructions on the native engine (its part above that of a GET 35 % fewer). Its method override is found without waiting when there is no form to read, its content type and length are read once, its JSON is read in one pass over the bytes, and what follows the handler waits for it once instead of once per layer.

### Upgrade notes

- `ServerTransportExchange.written` is new, for the author of a transport: `respond` returns it when the answer is written already, and the engine then does not wait for it.
