### Changed

- A server of `APP_PROCESSES` above 1 ends with exit code 1 when none of its processes serves and five starts in a row did not come to listen, however long they took. It counted only exits within a minute, and a boot that hangs takes too long for that: with two processes it tried for ever, `/up` did not answer, and no process manager saw it. While one process serves, the server stays up as before.

### Upgrade notes

- A server of `APP_PROCESSES` above 1 needs something that starts it again (systemd, or a container with a restart policy). An application that waits for its database or another service in its own boot (a service provider that runs a query) can now end with exit code 1 when all its processes start anew while that service does not answer. Before, such a server was tried again until the service was back, unless five processes exited within a minute.

### Fixed

- A server of `APP_PROCESSES` above 1 no longer takes another program on the port of a process that exited for that process. It started the process again and again without an end, also when none served. It does not start one now while the port is taken: an error names the port, and each try counts as one more exit and as a start that did not come to listen. A program that takes the port only during the boot of the new process is found at the next start.
