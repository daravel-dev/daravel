### Changed

- On Daravel's own native core (`DARAVEL_ENGINE=native`, `HTTP_NATIVE_BACKEND=core`) the headers of a request stay the bytes that came until something asks for them: one that is asked for by its name becomes a string then, and all of them only for what goes through them. A browser behind a proxy sends about sixteen, and an application reads two or three. What `request.headers` says is the same.
