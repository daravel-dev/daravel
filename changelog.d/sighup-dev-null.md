### Fixed

- `SIGHUP` to a server of `APP_PROCESSES` above 1 whose stdin is `/dev/null`, as systemd and `docker run` without `-i` start it, stopped the server with exit code 0 instead of swapping to the new release: `/dev/null` was taken for a terminal. A server that already runs `1.30.0-rc.1` there still stops on `SIGHUP`, so the deploy that brings this version needs a restart.
