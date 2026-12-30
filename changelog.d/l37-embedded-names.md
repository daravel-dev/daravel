### Fixed

- With `APP_PROCESSES` above 1 or `SERVER_SWAP=true`, an embedded worker that nothing registered (`SERVER_EMBED_WORKERS`, `serve --embed-worker`) is refused once at the start. Each process refused it for itself and was started again until the supervisor gave up.
