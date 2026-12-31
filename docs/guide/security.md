# Security

Report vulnerabilities privately as described in
[SECURITY.md](https://github.com/daravel-dev/daravel/blob/main/SECURITY.md).

Daravel is built with a **secure-by-default, defense-in-depth architecture**. Rather than requiring developers to manually remember security best practices, the framework enforces safe defaults at compilation, boot time, and request lifecycle boundaries.

---

## Secure by default

| # | Security Feature | Default Behavior | Enforcing Component |
| :-- | :-- | :-- | :-- |
| 1 | **Production Debug Guard** | `APP_DEBUG=true` combined with `APP_ENV=production` halts boot immediately | `ConfigValidator` |
| 2 | **Cryptographic Key Strength** | `APP_KEY` must be exactly 32 bytes (AES-256); a key of another length stops the boot. So does one byte repeated 32 times, which only `APP_ENV=testing` accepts, with a warning | `ConfigValidator`, `Encrypter` |
| 3 | **CORS Lockdown** | Browsers get no access from other origins until you mount `CorsMiddleware` and list them; wildcard `*` with credentials is refused | `CorsMiddleware` |
| 4 | **HTTP Security Headers** | Starter template injects `X-Content-Type-Options: nosniff`, `Referrer-Policy`, `X-Frame-Options: DENY` (HTML only), HSTS on HTTPS, and a [Content-Security-Policy](#content-security-policy) with per-request nonces when configured | `SecurityHeadersMiddleware` |
| 5 | **Strict Header Isolation (v1.4.1)** | Clears `dart:io` default headers and replaces values per response to prevent cross-request header accumulation | `ServerEngine`, `Response` |
| 6 | **Abuse & Rate Limiting** | Starter template throttles `login` (5/min per lowercased e-mail + IP) and `register` (5/min per IP) | `bootstrap/app.dart` |
| 7 | **Audit Log Sanitization** | Secrets, passwords and tokens are redacted by the name of their key in the log context, not inside the text of a message; the access log has no request bodies | `Logger` |
| 8 | **Secure File Uploads** | MIME types determined from file magic bytes (never extensions), PHP files refused by the `mimes`, `mimetypes` and `extensions` rules, disk traversal prevented | `detectMimeType`, `normalizeDiskPath` |
| 9 | **Anti-Timing User Enumeration** | Generic auth errors; one password check per failed login, against the stored hash when the account has a usable one and otherwise against a dummy hash of the configured driver and cost | `HashManager.checkLogin`, `equalizeLoginTiming` |
| 10 | **Production Readiness Audit** | `dartisan doctor --production` fails with actionable warnings on unsafe configurations | `dartisan_cli` |

```mermaid
flowchart TD
    ClientReq["Incoming HTTP Request"] --> TLS["TLS Termination / HSTS Check"]
    TLS --> ProxyGuard["TrustProxiesMiddleware\n(Ignores untrusted X-Forwarded-*)"]
    ProxyGuard --> SecHeaders["SecurityHeadersMiddleware\n(nosniff, frame guard, CSP)"]
    SecHeaders --> BodyGuard["BodyLimitsMiddleware\n(JSON and forms 1 MiB, other 50 MiB, JSON depth 64)"]
    BodyGuard --> RateLimit["RateLimiter Middleware\n(Leased O(1) counters)"]
    RateLimit --> Pipeline["App Controllers & FormRequest"]
    Pipeline --> DB["Database (Bound parameters & quoted identifiers)"]
```

---

## Anti-IP Spoofing & Trusted Proxies

When running behind reverse proxies (like Cloud Run, AWS ALB, Nginx, or Traefik), untrusted clients might attempt to spoof their IP address by injecting arbitrary `X-Forwarded-For` headers to bypass rate limits or access controls.

Daravel strictly ignores `X-Forwarded-*` headers by default:
```dart
String get ip => _forwardedIp ?? remoteAddress;
```
To enable proxy forwarding, register `TrustProxiesMiddleware` with your trusted CIDR ranges:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-trust-proxies -->
```dart
// bootstrap/app.dart
middleware.use([
  TrustProxiesMiddleware(
    proxies: ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'],
    // What nginx sets with the usual proxy_set_header lines.
    headers: {ForwardedHeader.forwardedFor, ForwardedHeader.forwardedProto},
  ),
]);
```
<!-- /include -->
Trust only the headers your proxies set or overwrite on every request: one a proxy passes through unchanged (nginx passes the client's `X-Forwarded-Host` and `-Port` unless told otherwise) lets the client choose the host and port. Or set `TRUSTED_PROXIES=10.0.0.0/8,172.16.0.0/12` and `TRUSTED_HEADERS=for,proto` and Daravel mounts it for you ([Deployment](deployment.md#behind-a-load-balancer), which lists the headers each proxy sets).

A request from an address outside `proxies` keeps its `X-Forwarded-*` headers, but they are ignored: `request.ip`, the scheme and the host stay those of the connection, keeping rate limits and audit logs reliable.

The same check decides whether a proxy's request id is taken: with `REQUEST_ID_TRUST_HEADER` set, only a trusted peer's id in that header replaces the server's, and only 8 to 128 of `A-Za-z0-9._-` ([Operations](operations.md#request-ids-and-trace-context)).

---

## Request Framing

Since 1.29, the default `dart:io` engine refuses with `400`, and closes the connection, a request with ambiguous body framing: one that carries `Transfer-Encoding: chunked` together with `Content-Length`, or names `chunked` more than once, as RFC 9112 allows. Since 1.37 also one whose `Transfer-Encoding` holds a control character or a no-break space beside `chunked`, which HTTP does not count as white space (RFC 9110 §5.6.3). On a transfer coding that does not end in `chunked`, `dart:io` already closes the connection without a response. Since 1.35 so it does on a chunked body whose lines have not the form of RFC 9112 (§7.1): one that a LF alone ends, one without a size, a control character in an extension, a second CR at the end, or a line over 1 KB.

---

## Response Headers & dart:io Isolation (v1.4.1)

In standard `dart:io`, `HttpServer` initializes responses with shared default header lists (`server.defaultResponseHeaders`). Calling `response.headers.add()` in typical servers appends values to this shared server list across requests, which previously led to duplicated headers (`nosniff, nosniff, ...`).

In Daravel `1.4.1`:
1. **Server Default Headers Cleared**: `server.defaultResponseHeaders.clear()` is called on startup.
2. **Replace Semantics**: `Response.writeTo()` replaces the values of a header and never adds to them.
3. **Semantics-Aware Frame Headers**: `X-Frame-Options` is only added to HTML responses; JSON API endpoints omit it cleanly.
4. **Obsolete Headers Retired**: Deprecated headers like `X-XSS-Protection: 1; mode=block` are no longer emitted.

---

## Content-Security-Policy

`SecurityHeadersMiddleware` sends no `Content-Security-Policy` unless you give
it one. With `contentSecurityPolicy:` it adds the header to HTML responses
(JSON answers do not need one), and keeps a policy a handler set itself:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-csp -->
```dart
// bootstrap/app.dart
final csp = Csp()
  ..defaultSrc(['self'])
  ..scriptSrc(['self', Csp.nonce]) // the request's 'nonce-...'
  ..styleSrc(['self', 'unsafe-inline'])
  ..imgSrc(['self', 'data:'])
  ..connectSrc(['self'])
  ..formAction(['self', 'https://pay.example.com'])
  ..frameAncestors(['none'])
  ..baseUri(['none']);

middleware.use([SecurityHeadersMiddleware(contentSecurityPolicy: csp)]);
```
<!-- /include -->

The builder quotes the keywords (`self` is sent as `'self'`, likewise `none`,
`unsafe-inline`, `strict-dynamic`, `sha256-...` and `nonce-...`) and writes
hosts and schemes (`https://cdn.example.com`, `data:`) as given. A source with
whitespace, `;`, `,` or a stray quote throws, so a value read from
configuration cannot add a directive. `directive(name, sources)` covers any
directive without its own method. `Csp.strict()` is a starting point
(`default-src 'self'`, scripts and styles with the nonce, `data:` images,
`object-src`, `base-uri` and `frame-ancestors` `'none'`, `form-action
'self'`), and `Csp(reportOnly: true)` sends the policy as
`Content-Security-Policy-Report-Only`, which reports violations without
blocking anything, to try it on a live site first.

**Nonces.** `Csp.nonce` stands for `request.cspNonce`: 16 bytes from a
CSPRNG in base64, made on first read and the same for the rest of the
request, so each page gets a new one. Put it on the inline scripts and
styles you write, and they run without `'unsafe-inline'`:

<!-- include: packages/daravel/test/docs/foundation_examples_test.dart#security-nonce -->
```dart
router.get(
  '/',
  (request) =>
      Response.html('<script nonce="${request.cspNonce}">start()</script>'),
);
```
<!-- /include -->

**`form-action` and redirects.** Chrome applies `form-action` to the
redirects that follow a form `POST` too. A form whose answer redirects to a
payment gateway or an identity provider is blocked unless that host is in
`form-action`, even though the form itself posts to your own site.

---

## Cryptographic Standards & Anti-Timing Protections

### Authenticated Encryption
Daravel's `Encrypter` implements **Encrypt-then-MAC** (`AES-256-CBC` + `HMAC-SHA256`) or `AES-256-GCM` with a 128-bit authentication tag.
* MAC comparisons utilize **`constantTimeEquals(expected, actual)`** to eliminate side-channel timing attacks.
* Nonces and IVs are generated using **`Random.secure()`** (OS-level CSPRNG).
* Zero-downtime key rotation is supported using `APP_PREVIOUS_KEYS`: those keys still decrypt and verify signed URLs, but never encrypt or sign. They verify no JWT: a JWT guard reads only `JWT_PREVIOUS_SECRETS`, so an old key verifies tokens only when it is listed there as well ([Authentication](auth.md#rotating-the-hs256-secret)).

### Dummy Hash Timing Equalizer
A failed login through `ModelUserProvider` costs one password check. The check runs against the account's stored hash when the account has one a check can run against, and otherwise against a dummy hash of the configured driver and cost. A check costs what the parameters of the hash it runs against cost: an account whose stored hash was made with other parameters than the configured ones is answered in another time, until a successful login rehashes it. With another provider, a login that finds no account runs that check only when it is sent a string credential whose name contains `password`, on the container's `HashManager`; what the check of an account it finds costs is up to the provider ([Authentication](auth.md#personal-access-tokens-sanctum)).

---

## Automated Security Suite

The security regression suite runs in CI. Among other things it tests:

* **SQL Injection**: OWASP SQLi payloads stay data: values are bound, and one used as a column name is quoted.
* **Forged Headers**: `X-Forwarded-*` from an untrusted peer is ignored; CR and LF in a header value are refused.
* **Tokens**: Tampered, expired and `alg: none` JWTs and expired personal access tokens are refused.
* **JSON Bomb & ReDoS**: JSON nesting limited to 64 levels with `BodyLimitsMiddleware`, JSON and form bodies capped at 1 MiB and other bodies at 50 MiB, the built-in pattern rules run in linear $O(n)$ time.
* **Path Traversal**: Storage paths cannot leave the root of their disk.

Run the security regression suite locally:
```bash
cd packages/daravel && dart test --tags security
```

## Auditing a running server

The suite above tests the framework. `dartisan security:audit` checks a
deployment: it sends single, harmless requests to a running server (no
floods, nothing that writes) and reports what is misconfigured, with the
fix for each finding.

```bash
dartisan security:audit                                   # APP_URL
dartisan security:audit --target=https://staging.example.com --json-path=/api/orders
dartisan security:audit --format=sarif --output=reports/audit.sarif
```

| Check | Finds |
| :-- | :-- |
| `DARAVEL-SEC-001` | `X-Content-Type-Options`, `Referrer-Policy`, framing protection on HTML, HSTS on HTTPS missing |
| `DARAVEL-SEC-002` | A version in `Server` or `X-Powered-By` |
| `DARAVEL-SEC-003` | `.env`, `.git`, the SQLite database, logs or `pubspec.yaml` served |
| `DARAVEL-SEC-004` | Path traversal to `.env` (`/..%2f.env`) |
| `DARAVEL-SEC-005` | `TRACE` echoing the request |
| `DARAVEL-SEC-006` | CRLF injection into response headers |
| `DARAVEL-SEC-007` | Stack traces in error responses (`APP_DEBUG=true`) |
| `DARAVEL-SEC-008` | A route failing on deeply nested JSON (with `--json-path`) |
| `DARAVEL-SEC-009` | CORS reflecting any origin, worse with credentials |
| `DARAVEL-SEC-010` | Cookies without `HttpOnly`, `SameSite`, or `Secure` over HTTPS |
| `DARAVEL-SEC-011` | `/metrics` without `METRICS_TOKEN` |
| `DARAVEL-SEC-012` | The log viewer without authentication |
| `DARAVEL-SEC-013` | A public host served over plain HTTP |
| `DARAVEL-SEC-014` | A script or stylesheet from another origin (a CDN) without `integrity` on the page |

Only content that proves a leak counts (a served `.env` must contain
`APP_KEY=` or similar), so a catch-all page that answers 200 is not a
finding. `--only=003,011` runs some checks. The command exits 1 when a
finding reaches `--severity` (`high` by default), and when no check could run
at all (nothing answered), so it can gate a deployment; a SARIF report shows
the findings in GitHub code scanning:

```yaml
- run: dart run bin/dartisan.dart security:audit --target=https://staging.example.com --format=sarif --output=audit.sarif
- uses: github/codeql-action/upload-sarif@v3
  if: always()
  with:
    sarif_file: audit.sarif
```

Audit only servers you run or may test.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Crypt::encryptString / decryptString` | `await Crypt.encryptString / decryptString` | `Crypt.decryptString` | Byte-compatible with APP_CIPHER=AES-256-CBC or AES-256-GCM. |
| `php artisan env:encrypt / env:decrypt` | `dartisan env:encrypt / env:decrypt` | `EnvironmentEncrypter` | Same .env.encrypted file (default and --readable); decrypted in memory at boot with DARAVEL_ENV_ENCRYPTION_KEY or LARAVEL_ENV_ENCRYPTION_KEY. |
