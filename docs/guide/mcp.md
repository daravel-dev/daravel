# MCP servers (daravel_mcp)

The [Model Context Protocol](https://modelcontextprotocol.io) lets AI
clients (Claude, ChatGPT, Cursor, agents of your own) call your
application: tools that do things, resources they read and prompts users
pick. Daravel has two MCP servers, for two audiences:

| | Your application's server | The development server |
| :-- | :-- | :-- |
| Package | `daravel_mcp` (Laravel's `laravel/mcp`) | `dartisan_cli` (Laravel Boost) |
| For | your users and their agents | coding agents working on the project |
| Offers | the tools, resources and prompts you write | routes, schema, models, logs, docs, `run_command` |
| Runs | Streamable HTTP in the server, and stdio | stdio, `dartisan mcp:serve` |

This page is about the first; the second is described in
[dartisan](dartisan.md#ai-coding-agents-mcp). They never share a class
name, so a file may import both.

> [!TIP]
> **The Daravel guide is an MCP server too.** `https://mcp.daravel.dev/mcp` serves
> the latest guide, from the main branch, in English and Indonesian: free, no
> account, read-only, with the tools `docs_search`, `docs_read`,
> `docs_pages` and `conventions`. To add it to Claude Code:
>
> ```bash
> claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
> ```
>
> Other clients take the URL as a remote (Streamable HTTP) server;
> [mcp.daravel.dev](https://mcp.daravel.dev) shows the rest. It is built
> with this package
> ([`apps/docs_mcp`](https://github.com/daravel-dev/daravel/tree/main/apps/docs_mcp)),
> and `dartisan mcp:serve` is its local counterpart that also knows your
> project. An agent without MCP starts at
> [daravel.dev/llms.txt](https://daravel.dev/llms.txt), which lists every
> page as Markdown.

```bash
dart pub add daravel_mcp          # or: dartisan pub:add mcp
```

## Tools

A tool is a class with a name, a description, validation rules and a
handler. The rules are Daravel's: they become the tool's `inputSchema`
(`rulesToJsonSchema`), and every call is validated before `handle` runs,
which receives only the validated attributes.

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-tool -->
```dart
final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
    'in_stock': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query').toLowerCase();
    final inStock = input.maybeBoolean('in_stock') ?? false;
    return {
      'products': [
        for (final p in _products)
          if (p.name.toLowerCase().contains(query) && (!inStock || p.stock > 0))
            {'sku': p.sku, 'name': p.name},
      ],
    };
  }
}
```
<!-- /include -->

- **What a handler returns**: a string (text), a map (`structuredContent`
  with its JSON as text), `McpContent` or a list of it (text, images, audio,
  embedded resources, resource links), or an `McpToolResult`.
  `McpToolResult.error('...')` is a failure the model reads and may correct.
- **Failed validation** is a tool error naming the fields (`isError: true`,
  the messages as text and under `structuredContent.errors`), not a protocol
  error: the model sees it and tries again. A malformed request (no `name`,
  `arguments` not an object, an unknown tool) is `-32602`.
- **Names are explicit**: 1 to 128 letters, digits, `_`, `-` and `.`; there
  is no reflection to derive them from the class. A bad or duplicated name,
  or a rule that does not exist, fails at boot.
- **`outputSchema`** declares the shape of the structured result (since MCP
  2025-06-18); `rulesToJsonSchema` writes one from rules. A tool with one
  must return a map or `McpToolResult.structured`.
- **`McpServerTool.from(name: ..., handle: ...)`** builds a small tool from
  functions.

### The request's zone

Handlers run in the zone of the HTTP request (or, over stdio, of the
message): `Auth.user()`, `Gate.authorize`, `DB.transaction`, `Cache` and
`Log` work as in a controller. A tool's `authorize` hides it: it is left
out of `tools/list` and unknown to `tools/call` for users it says no to.
`Gate.authorize` failing inside `handle` is a tool error with the policy's
message; so is a 404 of `findOrFail`. Any other exception is logged with its
stack trace and the model reads `An internal error occurred.` (the message
too with `APP_DEBUG=true`).

### Progress, logs and cancellation

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-progress -->
```dart
final class RestockAll extends McpServerTool {
  @override
  String get name => 'restock_all';

  @override
  String get description => 'Orders stock for every empty product.';

  // Hidden from the users who may not restock.
  @override
  Future<bool> authorize(McpContext context) => Gate.allows('restock');

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final empty = [
      for (final p in _products)
        if (p.stock == 0) p,
    ];
    context.log(McpLogLevel.info, 'Restocking ${empty.length} products.');
    for (final (index, product) in empty.indexed) {
      context.throwIfCancelled(); // notifications/cancelled
      _restocked.add(product.sku);
      context.progress(index + 1, total: empty.length, message: product.sku);
    }
    return McpToolResult.text('Ordered ${empty.length} products.');
  }
}
```
<!-- /include -->

`context.progress` sends `notifications/progress` when the client asked
for it (`_meta.progressToken`); each value must be higher than the last.
`context.log` sends `notifications/message` at or above the level the
client chose with `logging/setLevel` (`info` until then); a client of
2026-07-28 names a level in each request, or gets none. Over HTTP, the
first notification turns the response into a server-sent event stream:
the notifications as they come, then the result. A client must accept both
`application/json` and `text/event-stream`, as the specification asks, or
gets a 406. An endpoint with `streaming: false` answers in JSON only, without
notifications.

`notifications/cancelled` cancels `context.cancellation`, Daravel's
`CancellationToken`: `isCancelled` turns true, `throwIfCancelled()` throws,
a query does not start, and a `DB.transaction` rolls back instead of
committing. No response is sent for a cancelled request. A client of
2026-07-28 cancels over HTTP by closing the connection. The same happens to a
call whose HTTP request passes its timeout before the answer has begun, with
`HTTP_CANCEL_ON_TIMEOUT=enforce`; the client gets the `503`. When the cancellation reaches another isolate
than the one running the tool, it goes through the session store and is
seen within `MCP_STREAM_POLL`.

## Resources, templates and prompts

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-resources -->
```dart
final class CatalogOverview extends McpServerResource {
  @override
  String get uri => 'catalog://overview';

  @override
  String get name => 'overview';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) =>
      '# Catalog\n\n${_products.length} products.';
}

final class ProductPage extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'catalog://products/{sku}';

  @override
  String get name => 'product';

  @override
  String get mimeType => 'application/json';

  @override
  Map<String, Object> get rules => {'sku': Rules.required().alphaDash()};

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    for (final p in _products) {
      if (p.sku == params.string('sku')) {
        return {'sku': p.sku, 'name': p.name, 'stock': p.stock};
      }
    }
    throw McpError.resourceNotFound(uri);
  }
}
```
<!-- /include -->

`read` returns a string (text of `mimeType`), bytes (`List<int>`, sent
base64), `McpResourceContents` or a list of them, or any other JSON value.
Templates follow RFC 6570 levels 1 and 2: `{name}` matches one value
without `/` or `\`, also not as `%2F` or `%5C`, and `{+name}` may hold them.
The variables are validated against `rules` (`-32602` with the errors): give
one that becomes a part of a path rules of its own, for `..` is a value too.
A URI that matches nothing, or a 404, is `-32002` (resource not found), and
`-32602` to a client of 2026-07-28. Matching never backtracks, so a crafted
URI cannot make it slow.

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-prompt -->
```dart
final class DescribeProduct extends McpServerPrompt {
  @override
  String get name => 'describe_product';

  @override
  String get description => 'Writes a product description.';

  @override
  Map<String, Object> get rules => {
    'sku': Rules.required().alphaDash(),
    'tone': Rules.inList(const ['playful', 'formal']),
  };

  @override
  Object? handle(ValidatedData arguments, McpContext context) => [
    McpPromptMessage.user(
      'Write a ${arguments.maybeString('tone') ?? 'formal'} description of '
      'the product catalog://products/${arguments.string('sku')}.',
    ),
  ];
}
```
<!-- /include -->

A prompt's arguments are the top-level keys of its rules (required when
they say `required`), described by `argumentDescriptions`.

## Serving

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-server -->
```dart
final McpServerDefinition shop = McpServerDefinition(
  name: 'shop',
  version: '1.0.0',
  instructions: 'Search the catalog before answering questions about it.',
  tools: [SearchProducts(), RestockAll()],
  resources: [CatalogOverview()],
  resourceTemplates: [ProductPage()],
  prompts: [DescribeProduct()],
);

Application createShopApp() => Application.configure(basePath: '.')
    .withMcp(servers: [shop]) // also `dartisan mcp:app shop`
    .withPolicies((gate) => gate.define('restock', (user, _) => user != null))
    .withRouting(
      api: (router) {
        router.mcp('/mcp/catalog', server: shop, stateless: true);
        router.mcp('/mcp', server: shop).middleware([
          Mw.auth(['token']),
        ]);
      },
    )
    .create();
```
<!-- /include -->

`router.mcp` registers one route for `POST`, `GET` and `DELETE`, so its
middleware (`Mw.auth(['token'])`, `Mw.auth(['jwt'])`, `Mw.throttle(...)`,
your own) guards the whole endpoint, and the user it authenticates is the
one handlers see.

- **Stateful** (the default): `initialize` answers with an
  `Mcp-Session-Id` (256 random bits). The session is kept in the cache
  store `MCP_SESSION_STORE` (`process`, shared by every isolate of
  `serve --isolates=N`; `database` or `redis` across servers; `memory`
  holds an unset `APP_ISOLATES` to one isolate, and a server of several
  warns of it, as of an endpoint's own `sessionStore` of each isolate;
  with `APP_PROCESSES` above 1 the server warns of `process`, whose
  sessions each process keeps; read past the near copy of `CACHE_PROCESS_L1_TTL`, so a
  session ended in one isolate is gone at once in the others) for
  `MCP_SESSION_TTL` after its last request. It is bound to the user who
  started it: another user's request with it is a 403, and one whose user
  cannot be read (the store of the guard is down) fails with the guard's
  error, for a JWT a 503. A request without the
  header is a 400, with an expired one a 404 (the client starts again).
  While the store cannot be reached (Redis is down) it is a 503: the session
  is still there, and the client tries again later. In a batch, when a
  `logging/setLevel` cannot be saved, that call gets an error and the others their
  results: send only the failed one again.
  `GET` opens the session's stream of server messages, `DELETE` ends it.
- **Stateless** (`stateless: true`): nothing is kept, `GET` and `DELETE`
  are 405. For public read-only servers behind a CDN or on several
  machines without a shared store.
- **JSON only** (`streaming: false`): clients need only accept
  `application/json`; notifications are dropped and `GET` is 405.

The protocol revisions 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05
are spoken; answers follow the negotiated one (`title`, `structuredContent`
and resource links from 2025-06-18, annotations and audio from 2025-03-26).
JSON-RPC batches are accepted in the two older revisions only, as the
specification removed them in 2025-06-18, and hold at most `MCP_MAX_BATCH`
messages.

### Clients of 2026-07-28

The revision 2026-07-28 is spoken beside those four, on every endpoint and
over stdio, with nothing to switch on. It has no `initialize` and no
session: each request says in its `_meta` which revision it speaks and what
the client is and can do. `server/discover` tells a client what the server
offers, and which revisions it speaks without a handshake.

- **No session.** `context.session` holds what the request itself said, and
  has no `id`; nothing is kept for the next request, on a stateful endpoint
  either. `GET` and `DELETE` are a 405, and `Mcp.notify` cannot reach such a
  client.
- **The same guards.** The middleware of the route runs before every
  request. What `_meta` says of the client is its own word: the user is the
  one the middleware authenticated.
- **What the client can do** is in `context.session.clientCapabilities`. A
  tool that needs more throws `McpError(-32021, ...)` with the missing ones in
  `data`, under `requiredCapabilities`, which is a 400. Let it do so before it
  reports progress or starts long work: once the answer is a stream, its
  status is 200.
- **Error codes.** The revision keeps `-32020` to `-32099` for itself. For a
  code of an `McpError` that it gives no meaning, such as the older `-32042`,
  the client gets `-32603`, with the message and `data` of the error.
- **Headers.** Over HTTP, `MCP-Protocol-Version`, `Mcp-Method` and, for a
  tool, a prompt or a resource, `Mcp-Name` repeat what the body says. When
  one is missing, comes twice or says something else, the request is a 400
  (`-32020`), so a proxy must pass them on as they are.
- **Leaving is cancelling.** The server learns that a client has closed the
  connection only while it writes to it. A call that has sent nothing for
  `MCP_STREAM_AFTER` (`5s`) is therefore answered with an event stream from
  then on, which has no request timeout and writes a comment every 15 seconds
  until the result is there. When the server drains, a stream ends and its
  call is cancelled. An endpoint with `streaming: false` does not learn that
  its client has gone, nor does a call that sends nothing under
  `HTTP_CANCEL_ON_TIMEOUT=enforce`: there the timeout stops it.
- **A stream ends the route.** When it begins, the middleware around the route
  comes to its end while the call still runs: a lock that one of them holds is
  given back, and so is the turn of `HTTP_MAX_CONCURRENCY`. Take such a lock
  in the tool, or have silent calls waited for, with `MCP_STREAM_AFTER=0` or,
  for one endpoint, `streamAfter: Duration.zero`: such a call has the request
  timeout, and does not learn that its client has gone. A call is waited for
  in any case inside a transaction that a middleware opened around the route,
  where what it reports comes with its result, and once the server drains,
  where it is left out. A transaction belongs in the tool all the same: a
  tool that throws is answered with its failure, for clients of every
  revision, and the transaction around the route commits.
- **Caching.** Lists and resources say that they are not to be cached
  (`ttlMs: 0`, `cacheScope: private`), since `authorize` may show the next
  user something else.

A revision that the server does not know is a 400 with `-32022` and the list
of those it does.

### Messages to a session

`Mcp.notify(server, sessionId, method, params: ...)` queues a notification
for the session's `GET` stream from anywhere (a queued job, a listener),
whichever isolate holds the stream. Messages are numbered: a client that
reconnects with `Last-Event-ID` gets the ones it missed (the last
`MCP_STREAM_REPLAY`). A newer stream of the session replaces the older one,
so no message is sent twice, and streams end when the server drains. For an
endpoint with a `sessionStore` or `sessionTtl` of its own, pass the same as
`store:` and `sessionTtl:`. A message is kept for that time from its
publication on, also when the session goes on, and of messages that nobody
reads the last 1000 are.

### stdio

With `mcpAppCommands` (from `package:daravel_mcp/commands.dart`) in
`bootstrap/commands.dart`, `dartisan mcp:app [name]` serves one of the servers given to `withMcp` over
stdin and stdout, for a desktop client: in the AOT bundle too. stdout
carries only protocol messages; logs and `print` go to stderr.
`--user=<id>` authenticates every message as that user; the command ends with
an error when nobody has that id, and a message is answered with an error once
the user is deleted.

```json
{
  "mcpServers": {
    "shop": { "command": "dart", "args": ["run", "bin/dartisan.dart", "mcp:app", "shop"] }
  }
}
```

## Security

- **Origins.** A browser request whose `Origin` is not `APP_URL`'s, not in
  `MCP_ALLOWED_ORIGINS` (`*` for any) and not `localhost` in
  `APP_ENV=local` or `testing` is a 403: a page cannot reach a local server
  through DNS rebinding. Requests without `Origin` (desktop clients, other
  servers) pass.
- **Limits.** Bodies above `MCP_MAX_BODY` (4 MiB) are a 413, JSON deeper
  than `MCP_MAX_JSON_DEPTH` (64) a 400 before it is decoded, URIs longer
  than 4 096 characters a `-32602`, as is an `initialize` whose `clientInfo`
  and `capabilities` take more than 64 KB. `dartisan mcp:app` keeps to the same
  settings: a line above the body limit is a parse error without being held
  whole, and one that nests deeper, or a larger batch, a `-32600`.
- **Sessions** are bound to their user, their ids never stored as cache
  keys (a SHA-256 is), and a stateless client cannot cancel another
  client's request.
- **Errors** carry no stack trace. The client reads what is meant for it: an
  `McpError`, validation messages, and the message of an exception with a 4xx
  status, such as the 403 of `Gate.authorize`. The text of any other exception
  is sent with `APP_DEBUG=true` only.

Put a rate limit on authenticated endpoints (`Mw.throttle('mcp')` with a
`Limit` per user); sessions also count against the cache store's entries
(`CACHE_PROCESS_MAX_ENTRIES`).

## Testing

`McpTestClient` (`package:daravel_mcp/testing.dart`) speaks Streamable
HTTP through a `TestClient`, so the same test runs in process or over a
real socket (`DARAVEL_TEST_TRANSPORT=socket`), with `actingAs` and
`withToken`:

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-test -->
```dart
final mcp = McpTestClient(TestClient(app), path: '/api/mcp/catalog');
await mcp.initialize();

(await mcp.listTools())
  ..assertToolExists('search_products')
  ..assertToolHidden('restock_all'); // a guest may not restock

(await mcp.callTool('search_products', {'query': 'tea', 'in_stock': true}))
  ..assertToolSucceeded()
  ..assertStructured({
    'products': [
      {'sku': 'TEA-01', 'name': 'Green tea'},
    ],
  });

(await mcp.callTool(
  'search_products',
  {},
)).assertToolValidationErrors(['query']);
```
<!-- /include -->

With `protocolVersion: '2026-07-28'` the client speaks that revision;
`initialize()` then asks `server/discover`, so the same test runs with
either. `assertToolFailed`, `assertTextContains`, `assertError(code)` and
`assertNotified('notifications/progress')` check the rest; a streamed
response's notifications are in `notifications`. The
[`mcp_demo`](https://github.com/daravel-dev/daravel/tree/main/apps/mcp_demo)
application has a public stateless server and a token-protected workspace
server with policies, transactions and progress, and their tests.

Not covered yet: sampling, elicitation, roots, completions and resource
subscriptions; of 2026-07-28 also `subscriptions/listen`, input-required
results, tool parameters in headers (`x-mcp-header`) and the extensions,
such as tasks.
