### Changed

- `redactUrl` and `redactUrlInText` leave `https://cdn.example.com:8443/logo@2x.png` whole (#1035): the `@2x.png` with which a web URL ends was read as the end of a password, and the port and the file name were masked. The same goes for `redactUrlPassword`.

### Upgrade notes

- New public name in `package:daravel/daravel.dart` and `package:daravel/foundation.dart`: `secretUrlPaths`, the addresses whose path `redactUrl` and `redactUrlInText` mask. Both take `secretPaths:` to add others to a call (`[...secretUrlPaths, 'chat.example.com/hooks/']`): a host and the start of a path. An entry in another form (`https://…`, a port) would never match, and is refused with an `ArgumentError`.
- Logs and error messages show less of some URLs: a percent-encoded URL that holds a secret is `***` whole (`?next=***`), and a Slack, Discord or Telegram webhook URL ends after the known part of its path (`https://hooks.slack.com/***`). Code that reads such a message, not the URL itself, sees the difference. `redactUrlInText` can also take words from a line without a password, when a word stands where the port of a URL would and `user@machine` follows (`redis://host:port failed for app@db:22`, `docker://nginx:latest root@node1`).

### Fixed

- Security: three forms of URL that applications log kept their secret readable in logs and error messages (#1035). `redactUrl` and `redactUrlInText` now mask a nested URL that is percent-encoded, once or twice, in a query value, a fragment or a path segment (`?next=https%3A%2F%2Fadmin%3As3cret%40db%2Fshop` becomes `?next=***`; one that holds no secret stays as it is); and the webhook URLs of Slack, Discord and Telegram, whose path is the secret. `redactUrlInText` also masks a password with a space in a URL that is not of the web (`postgres://app:correct horse@db/shop`), when what stands around the `@` reads as a password and a server. A log line that names a server, with or without its port, and then somebody's address (`redis://cache:6379 refused, ask ops@example.com`) stays as it is. A name with an encoded `=` inside it (`?passwo%3Drd=x`) is recognised.
- `redactUrl` and `redactUrlInText` give the same text when they are applied to their own result, except for a contrived text in which more than a few URLs hide each other.
