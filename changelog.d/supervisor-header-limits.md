### Fixed

- With more than one isolate (`APP_ISOLATES`, `serve --isolates`) the workers applied the default header limits, whatever `HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADER_LINE_BYTES` and `HTTP_MAX_HEADERS` (`ServeOptions.maxHeaderBytes`, `maxHeaderLineBytes` and `maxHeaders`) said: a stricter limit was not applied, and with a wider one, or `0` for none, a request over the default was still refused with `431`. Each worker builds its options from the supervisor's, and these three were left out. With one isolate the limits were applied. So since 1.28.0, which added the limits.
