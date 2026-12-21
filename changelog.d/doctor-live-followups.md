### Fixed

- `dartisan doctor --live --url` connects to the loopback addresses checked for `localhost` over HTTP and HTTPS. It closes stalled TLS handshakes at the five-second deadline (#942).
- `dartisan doctor --live` prints the target URL without user info, query or trailing `?` (#942).
- Live diagnosis errors stop at the first LF, CRLF or CR and fit in 300 characters including the ellipsis. URLs and DSNs, including password-only Redis URLs, are redacted before truncation (#942).
