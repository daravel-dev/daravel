### Fixed

- A request is JSON, or a form, by the media type of its `Content-Type` alone, not by its parameters: an upload whose `boundary` contains `json` was held to the 1 MiB of a JSON body (`413`), and a text body with `json` in a parameter was read as JSON (`400`).
- When a temporary file of an upload cannot be deleted after the response, the others of the request are deleted all the same, and a file that is already gone is no error.
- The debug error page masks a sensitive route parameter in the URL and path in every encoding it stands in, also when it stands there more than once.
- `withUpstream(shadowSampleRate:)`: the upstream's `timeout` covers the whole answer of a replay. It started anew with every part of the body, so an upstream that sent its body slowly held a place under `shadowMaxConcurrency` far longer.
