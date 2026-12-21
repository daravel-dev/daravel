### Changed

- Performance: a request reads its peer address from the connection the first time `remoteAddress`, `ip` or `ips` is used, not when it is made. Each connection the server accepts asks its socket for the peer once and keeps it, so a request on a kept-alive connection makes no `getpeername` calls (`dart:io` made two for every request), and `ip` read after the client has gone still gives the address. The address returned is unchanged. (#750)
