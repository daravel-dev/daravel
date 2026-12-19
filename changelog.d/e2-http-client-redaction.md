### Added

- `redactUrl(url)` masks user-info passwords, including those of URLs nested in its path or query, and sensitive query and fragment values for messages and logs. `redactUrlInText(text)` masks every URL in free-form messages: each `scheme://` starts one, whatever separates it from the text before, and each URL is masked within itself, so a URL without credentials beside one with credentials stays whole. `sensitiveKeyNames`, `normalizeKeyName`, and `isSensitiveKeyName` provide the shared names and comparisons used by URL redaction and logging.
- The first password-shaped `name:password@` segment of a URL's path is masked whatever its authority holds: a port, an IPv6 host, or user info of its own (`https://cdn.example:8443/x/app:***@files/a.jpg`, `https://[::1]/x/app:***@files/a.jpg`, `https://u:***@h/x/app:***@files`).
- Query and fragment names are compared percent-decoded, without punctuation or characters outside ASCII; `redactUrl` and `redactUrlInText` never throw. A name with a broken escape (`toke%4n`) is masked when it reads as a sensitive name with every broken `%` dropped alone, with one character after it, or with two.
- Documented limits, each left unmasked: a password that starts with digits and holds `?`, `#`, or a second `/` (not valid user info under RFC 3986); a password holding `scheme://` past its start; a name encoded twice; a broken-escape name that needs different drop counts (`to%Zke%n`); a path password holding `=`, `&`, `;`, or `/`; a second `name:password@` path segment; and a port-shaped password before a later `name:password@` segment, which keeps the port shown.
- `Http.isIdempotent(method)`, `ConnectionException.method`, and `ConnectionException.mayHaveBeenSent` support retry decisions based on the request method and connection phase.

### Fixed

- HTTP client, S3, configuration, upstream, and metrics-command messages display URLs through the shared redactor. Request objects and `ResponseTooLargeException.url` retain their values for application code.
- `Http.retryOnConnectionOr5xx` and `Http.retryOnConnectionOnly` retry connection failures after possible delivery only for idempotent methods. Failures before connection opening remain retryable. Selecting `retryOnConnectionOr5xx` opts into retrying responses with status 429 or 5xx for every method.
- `RoomServiceClient` (daravel_livekit) no longer sends a Twirp call again after a connection failure the server may have received (`ConnectionException.mayHaveBeenSent`); a connection failure before the call went out, other than a timeout, is still tried again.
- S3 (daravel_s3) `ConnectionException`s carry `method` and `mayHaveBeenSent`: true once any attempt of the call opened a request, and while its response body is read; false only when no attempt got past opening its connection. `S3Client.bodyStream` and `readBody` take an optional `method:` (`GET` by default) for the exception. S3's own retries are unchanged.
- `UnreachableUrl` and `InvalidUrl` (daravel_medialibrary) mask a password-shaped `user:pw@` in the URL path of their message.
- Broadcast error summaries are limited to 120 characters. Sub-second timeout messages use milliseconds.
- Redis URL configuration preserves complete user-info passwords for standalone, Sentinel, and Cluster connections.
- Log handlers render values that cannot be converted to text as `[UNLOGGABLE: <type>]`, escape console channel names, and redact every URL in readiness messages.

### Upgrade notes

- Upgrading can change logs and messages: the default `LOG_REDACT` names include `signature`; URL-bearing messages mask sensitive values; retry helpers require an idempotent method after possible delivery. New public names: `redactUrl`, `redactUrlInText`, `sensitiveKeyNames`, `normalizeKeyName`, `isSensitiveKeyName`, `Http.isIdempotent`, `ConnectionException.method`, `ConnectionException.mayHaveBeenSent`.
