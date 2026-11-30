### Fixed

- A response that cannot be written whole (a stream that does not match its declared length, a source that fails, a response that cannot be ended) is a failed write of its request: logged once as `Failed to write response` with the type of the error and the first line of its text (200 characters at most, without what `dart:io` quotes of the response in it), counted in `ServerEngine.writeFailures` and `http_response_write_failures_total{worker}`, its request terminated as any other, and its connection closed.
