### Changed

- Request ingress copies less: `Headers.fromHttpHeaders` takes the lower-case names dart:io gives as they are and copies each name's values in one list (1.65 to 1.12 µs for 12 headers, AOT), and a route lookup with its binding drops from 0.65 to 0.36 µs: the kernel no longer copies the matched parameters (the public `Request.bindRoute` still does), a segment with no `%` is not decoded, a path is split in one pass, and a lookup without a host allocates no predicate (#445).

