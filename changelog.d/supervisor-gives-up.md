### Changed

- A server of `APP_PROCESSES` above 1 ends with exit code 1 when none of its processes serves and five starts in a row did not come to listen, however long they took. It counted only exits within a minute, and a boot that hangs takes too long for that: with two processes it tried for ever, `/up` did not answer, and no process manager saw it. While one process serves, the server stays up as before. Run it under something that starts it again (systemd, or a container with a restart policy).
