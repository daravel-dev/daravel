### Changed

- The operating system watches the connections to PostgreSQL, MySQL, MariaDB and Redis (TCP keep-alive): after 30 seconds without a word it asks the other side for a sign of life, three times, ten seconds apart, and what was sent and not received within a minute it gives up. About a minute after a server has vanished, whatever waits for it hears so, and a firewall that forgets idle connections sees that they are in use. Those to PostgreSQL had the timings of the system, two hours on Linux; the others were not watched. The connections that Daravel's own native core opens still have those timings. A driver of your own gets the same from `ClientSockets.keepAlive`.

### Fixed

- Redis: a subscription never noticed that its server had vanished without closing the connection, as after a power cut, or behind a firewall that forgot it. A server of several then heard no broadcast of the others until it was started again.
