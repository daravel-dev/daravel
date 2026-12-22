### Changed

- A request with more than one `Host` line is answered with 400 and its connection closed, as RFC 9112 §3.2 asks and nginx does; the last line was taken before.
