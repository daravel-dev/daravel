# HTTP client

`Http` sends outgoing requests to payment gateways, messaging APIs and other
services, with Laravel's `Http::` API. It uses one pooled `dart:io` client per
application, so connections are reused.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-request -->
```dart
Future<Object?> createCharge(String apiKey) async {
  final response = await Http.withToken(apiKey)
      .baseUrl('https://api.example.com')
      .timeout(10.seconds)
      .retry(3, delay: 200.milliseconds)
      .acceptJson()
      .post('/v1/charges', json: {'amount': 5000, 'currency': 'idr'});

  response.throwIfFailed(); // RequestException on 4xx/5xx
  return response.json('id'); // dot paths: response.json('data.0.id')
}
```
<!-- /include -->

- Requests: `get` and `head` (with `query:`), `post`, `put` and `patch` (with
  `json:`, `form:` or a raw `body:`), `delete`.
- Options: `baseUrl`, `withHeaders`, `withToken`, `withBasicAuth`,
  `withUserAgent`, `accept` / `acceptJson`, `asForm` (send `json:` maps as a
  form, lists and maps in them as `items[0][price]=…`, a boolean as `1` or
  `0`, a `null` not at all, as from Laravel), `timeout` (30 s by default, as
  in Laravel: one deadline for
  connecting, sending and reading the whole body; when it passes the
  connection is closed), `maxResponseSize(bytes)` (32 MiB by default,
  `HttpClientFactory.maxResponseBytes`; a larger body throws
  `ResponseTooLargeException` and closes the connection, `null` for no
  limit), `withoutRedirecting()` (a redirect is returned as the response;
  by default up to five are followed, to any host: those of `get` and
  `head`, and the `303` of a `post`, with a `GET`).
- When a redirect leads to another origin, `Authorization` and `Cookie` stay
  behind. Every other header goes along, as in Laravel, also one that holds a
  secret, such as `X-Api-Key`: send such a request with
  `withoutRedirecting()`. The body of a request is never sent on.
- A request belongs to the work that sends it: when a job passes its
  `timeout`, or an HTTP request its own with `HTTP_CANCEL_ON_TIMEOUT=enforce`
  ([operations](operations.md)), the connection is closed and the call throws
  `OperationCancelledException`, which `retry` does not try again. The other
  side may have received it: send an idempotency key with a payment, and run
  a call that must not be cut off in `CancellationToken.uncancellable`.
- A gzip answer whose body ends in the middle, because the server died or
  something on the way cut it, throws `ConnectionException`. In Laravel it is a
  response with a short body: curl does not notice the cut. A client of your own
  (`HttpClientFactory(clientFactory:)`) uncompresses by itself: there a cut goes
  unnoticed, and a redirect whose own page is damaged gzip fails.
- `retry(times, delay:, when:)` tries up to `times` times when the connection
  fails or the response is 4xx/5xx, or when `when(response, error)` says so,
  and returns the last response. Laravel's `retry` throws a
  `RequestException` once its tries run out (its `throw` argument, `true` by
  default); here call `throwIfFailed()` on the response for the same. A
  connection that cannot be made, or a timeout, throws `ConnectionException`,
  TLS failures included; its message shows the URL with the password and
  the values of sensitive query and fragment parameters (`token`,
  `api_key`, `signature`, `key[]`, `#access_token=`, ...) masked, each
  value up to the next `&` or `#`. A percent-encoded URL in a value or in
  the path that holds such a secret is shown as `***` whole
  (`?next=***`), and so is the secret part of a Slack or Discord webhook
  or a Telegram bot URL (`https://hooks.slack.com/***`). The request keeps
  the URL for code. For your own messages, `redactUrl(url)` and
  `redactUrlInText(text)` do the same;
  `secretPaths: [...secretUrlPaths, 'chat.example.com/hooks/']`
  adds an address whose path is a secret to that call.
  As in Laravel, every failed response is retried by default.
  A `POST` or `PATCH` whose connection fails once the status and all headers of
  its answer have come is not: the other side may have done what it asked. A
  `when:` of your own can say so. One that fails before that, a timeout without
  an answer too, is sent again, though it may have been done as well: the two
  `when:` below do not.
  `backoff:` replaces the fixed delay (`Http.exponentialBackoff()`, or
  `Http.backoffSequence([...])` for Laravel's `retry(3, [100, 200])`),
  `jitter:` (0 to 1) spreads the waits, and `when: Http.retryOnConnectionOr5xx`
  (connection errors, 429 and 5xx) or `Http.retryOnConnectionOnly` leaves
  the other client errors alone. Both retry a connection failure after the
  request may have been sent only for an idempotent method (`GET`, `HEAD`,
  `OPTIONS`, `TRACE`, `PUT`, `DELETE`; RFC 9110): sending a `POST` or `PATCH`
  again could act twice. A 429 or 5xx is a response, so
  `retryOnConnectionOr5xx` retries it for every method; selecting that
  predicate opts into retrying a `POST` answered with 5xx. A `POST` that was
  answered with a `303` is never sent again, also when the `GET` that follows
  fails: you get that error or response. `honorRetryAfter: true`
  waits what a
  `429` or `503` asks in `Retry-After`, at most `maxRetryAfter` (10 s):

  ```dart
  await Http.retry(
    3,
    backoff: Http.exponentialBackoff(),
    jitter: 0.2,
    when: Http.retryOnConnectionOr5xx,
    honorRetryAfter: true,
  ).get(url);
  ```
- Responses: `status`, `body`, `json([path, fallback])`, `jsonMap()`,
  `header(name)`, `successful` (2xx), `ok` (200), `redirect`, `clientError`,
  `serverError`, `failed`, `bodyBytes` (the body as received, for binary
  responses), and `throwIfFailed` / `throwIfClientError` /
  `throwIfServerError`.

## When a service is down

When an external API hangs, every request of yours that calls it waits for
the whole timeout. `breaker()` stops calling a service that keeps failing,
and tries it again later. It is off unless you ask for it, and is
Daravel-only: Laravel has no equivalent in its HTTP client.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-breaker -->
```dart
/// Every call to the gateway starts here, so that all share the settings.
PendingRequest gateway() => Http.baseUrl('https://api.example.com')
    .timeout(5.seconds)
    .breaker(
      service: 'payments',
      failures: 5,
      within: 1.minutes,
      coolDown: 30.seconds,
      maxConcurrent: 20,
    );

Future<Object?> chargeStatus(String id) async {
  try {
    final response = await gateway().get('/v1/charges/$id');
    return response.throwIfFailed().json('status');
  } on HttpBreakerException catch (error) {
    // Nothing was sent. Without this catch the client gets a 503.
    return {'status': 'unknown', 'retry_after': error.retryAfter.inSeconds};
  }
}
```
<!-- /include -->

- **Opens** when at least `failures` calls (5) failed within `within`
  (1 minute, counted in tenths, so up to 6 s more) and they are at least `share` (0.5, half) of the calls that
  finished. A failure is a connection error, a timeout or a 5xx answer. A
  4xx is an answer, and an error of your own code, a disk or an attachment
  is not the service's; a timeout counts even when a slow disk or
  attachment caused it. A busy service with a few errors stays in use;
  `share: 0` opens on the number alone.
- **A service that dies** after a busy minute is not kept in use by its
  old successes: `share` is also met when it is met over the latest part of
  the window. When every call fails, the breaker opens once a fifth of
  `within` (12 s) has passed since the first failure and `failures` calls
  have failed within the window, or sooner. One caller that
  waits 30 s for each call never gets to five in a minute: shorten its
  `timeout`, or raise `within`. With a service that hangs the first failures come only when the
  first calls time out, so keep `timeout` short for busy callers too.
- **While open**, calls throw `HttpBreakerException` at once and nothing is
  sent. `service` names the service and `retryAfter` says how long until it
  is tried again.
- **After `coolDown`** (30 s) the next call goes through and the others
  still fail. An answer below 500 closes the breaker; another failure
  starts the cool-down again. That call is one of your own, a `POST`
  perhaps, not a health check.
- **`service`** is the name that calls share, whatever their URL. Without
  it each host and port counts for itself. Configure a service in one
  function, as above: the settings are those of each call, except `within`,
  of which one holds for all calls to the service.
- **`maxConcurrent`** refuses a call at once while that many to the service
  are running (`isFull` is true then). There is no limit by default. Set it
  for a service that may hang: the breaker only learns of that when the
  first calls time out, and until then nothing else bounds how many wait.

`HttpBreakerException` is a `ConnectionException`, so code that already
falls back when the service cannot be reached does so here too. A request
that does not catch it is answered `503 Service Unavailable` with
`Retry-After`, and the body does not name the service. The
`ConnectionException` of a call that was made stays a 500.

With `retry`, every try counts. Once the breaker is open no further try is
made, and the call ends with the answer or error of its own last try. A
call that is refused at the start is not retried. A `sink` counts as part
of its call: a download that breaks off is a failure. For several calls at
once (`Future.wait`), each one counts.

Each isolate counts for itself: with 8 workers, each has to see enough
failures of its own before it stops calling, and each sends its own call
after the cool-down. `maxConcurrent` is per isolate too. The log has one
line for each change of state, and none for a request that ended in
`HttpBreakerException` (full services warn once a minute at most), and `/metrics` shows
`http_client_breaker_state{service,state}` and
`http_client_breaker_refused_total{service,reason}`
([Operations](operations.md)).

A call that is cut off because the time of its request or job ran out
(`HTTP_CANCEL_ON_TIMEOUT=enforce`, a job past its `timeout`) counts as a
failure once it has run for 10 s. A shorter one counts neither way, since it
may have had only a moment left, and so does a call that is cancelled for
another reason. With `observe` the call goes on to its own `timeout`, and
what comes of it counts. Where requests have less than 10 s, give the call a
`timeout` below theirs, or a service that hangs never opens the breaker.

The breaker works with `Http.fake` as with the network, and reads
`Clock.now()`, so a test opens it with failing stubs and passes the
cool-down with `travel`. `Http.factory.restore()` forgets every service.

## Uploads

`attach(name, contents)` sends the request as `multipart/form-data`, as
Laravel's `Http::attach()`. The contents can be a `File`, bytes, a `String`
or a `Stream<List<int>>`. `form:` fields, or the entries of a `json:` map
(a nested map or list as its JSON), are sent as text parts before the
files:

```dart
await Http.withToken(token)
    .attach('document', File('storage/app/report.pdf'))
    .attach('thumbnail', pngBytes, filename: 'thumb.png')
    .post('https://api.example.com/v1/media', form: {'folder': 'reports'});
```

- The body is streamed. A file or stream is read only as fast as the
  connection sends it, so a large upload is not held in memory. The
  `timeout` covers the whole upload.
- `filename` defaults to the file's name. `contentType` defaults to the type
  of the file's extension (`application/octet-stream` when there is none);
  a part without a file name gets no content type. `headers:` adds headers
  to the part, except `Content-Disposition` and `Content-Type`, which the
  part sets itself (`ArgumentError`).
- When every length is known (files, bytes, text, and streams given
  `length:`), the request has an exact `Content-Length`. Otherwise it is
  sent chunked. A stream that gives a different number of bytes than its
  `length:` throws `StateError`.
- A file that cannot be read throws its `FileSystemException` before
  connecting. An error from a stream while sending is thrown as it is, not
  as a `ConnectionException`.
- `retry` reads a file again on each try. A stream can be read only once,
  so a request with a stream part is sent once.
- Only `"`, CR and LF in a part's name or file name are percent-encoded,
  as browsers do; everything else, such as `résumé.pdf`, is sent as UTF-8.
  A line break in a header value throws
  `ArgumentError`. A raw `body:`, or a `json:` value that is not a map,
  cannot be sent with attachments and throws `ArgumentError`.

## Downloads

`sink(disk, path)` streams the body of a successful response to a
`Storage` disk, as Laravel's `sink()`; `sinkToFile(file)` streams it to a
file. The body is written as it arrives, so a large download is never held
in memory:

```dart
final response = await Http.withToken(token)
    .timeout(2.minutes)
    .maxResponseSize(200 * 1024 * 1024)
    .sink(Storage.disk('s3'), 'media/2026/11/abc.pdf')
    .get(url);
response.bytesWritten; // the bytes written
response.header('content-type');
```

- The response's `body` is empty and `bytesWritten` is the size written.
- Any 2xx body is written, so a `204` or a `HEAD` request writes an empty
  file. Only a 2xx body is written: a failed response is read as usual and
  keeps its `body`, for `throwIfFailed` or an error message, and a file
  already at the path is kept.
- The `timeout` and `maxResponseSize` cover the download. Raise
  `maxResponseSize` (32 MiB by default) or pass `null` for larger files.
  When either runs out, the connection is closed and nothing is kept:
  `sinkToFile` writes to a temporary file beside the target and renames it
  when complete, and the local disk does the same. Once the whole body has
  arrived, the disk takes the time it needs to finish.
- An error of the disk or file, such as a `FileSystemException`, is thrown
  as it is, not as a `ConnectionException`, and the connection is closed.
- With `retry`, only the try that succeeds is written.

## Testing

`Http.fake` answers requests without the network and records them:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#http-client-fake -->
```dart
final http = Http.fake({
  'api.example.com/v1/*': Http.response({'id': 'ch_1'}, 201),
  'hooks.example.com/*': Http.sequence([
    Http.response({'error': 'busy'}, 503),
    Http.response({'ok': true}),
  ]),
  'slow.example.com/*': (ClientRequest request) => Http.response('ok'),
});
Http.preventStrayRequests(); // unstubbed URLs throw instead of answering 200

await createCharge('sk_test'); // the code under test

http.assertSent(
  (request) =>
      request.url.host == 'api.example.com' && request.json('amount') == 5000,
);
http.assertSentCount(1);
http.assertNotSent((request) => request.method == 'DELETE');
```
<!-- /include -->

Patterns match like Laravel's: `*` is a wildcard and a missing scheme is
allowed, so `example.com/*` also matches `https://shop.example.com/x`.
Without stubs, every request answers an empty 200.

`Http.fake` reads every part of a multipart request into
`request.parts` (`ClientPart`: `name`, `filename`, `contentType`,
`bytes`, `text`). `request.hasFile(name, contents:, filename:)` works like
Laravel's `hasFile`: it looks at every part, so a text field of that name counts
too unless `filename:` is given. `request.data()` gives each text field's value,
and each file as its `ClientPart`:

```dart
http.assertSent(
  (request) =>
      request.hasFile('document', filename: 'report.pdf') &&
      request.data()['folder'] == 'reports',
);
```

A stub body is written to the sink of a request that has one.
`Http.response(stream)` answers with a `Stream<List<int>>`, read once, to
test a download chunk by chunk; return it from a function to answer more
than one request:

```dart
Http.fake({
  'cdn.example.com/*': (ClientRequest request) =>
      Http.response(File('test/fixtures/report.pdf').openRead()),
});
```
