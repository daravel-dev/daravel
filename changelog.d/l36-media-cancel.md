### Fixed

- Media library: a download of `addMediaFromUrl` that is given up during the TLS handshake ends its connection attempt at once (#1034). The attempt stayed pending until its own time limit, since closing a socket does not end a handshake on it.
