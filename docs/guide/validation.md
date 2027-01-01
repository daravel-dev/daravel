# Validation

Validate a request inline with Laravel's rule strings, or with typed rules
from `Rules`, which chain:

```dart
final data = await request.validate({
  'email': 'required|email|unique:users',
  'password': 'required|min:8|confirmed',
  'role': Rules.required().inList(['admin', 'editor']),
  'tags.*': 'string|max:20',
});
data.string('email'); // typed access to validated input only
```

`integer`, `number`, `decimal`, `boolean` and `dateTime` convert what was sent:
the `'42'` of a form is `42`, and `data.list<int>('ids')` does so for each item.
A value that has no such form is a `StateError`, so the rules have to guarantee
it (`integer`, `ids.*`). `string` is the text of any value, `'10'` for a number.

With chains the compiler checks the rule names and their arguments:

```dart
router.post('/users', users.store).rules({
  'email': Rules.required().string().email().max(255).unique('users'),
  'age': Rules.nullable().integer().min(18),
  'avatar': Rules.nullable().image().max(2048),
});
```

Any `Rules.x()` starts a chain, each step adds the rule of the same name, and
a chain validates, reports and documents (OpenAPI) exactly like the matching
string. Strings, rule objects and chains mix freely in one list.

Rule strings are parsed when a request is validated, as in Laravel. A typo is
therefore not found at boot: every request that reaches those rules is answered
500, in a test or in production. `dartisan lint` (`invalid_validation_rule`)
reports it before that, with the line, including a missing argument such as
`max` without a value. Both suggest the nearest rule: `Unknown validation
rule "emial" (did you mean "email"?)`.

Failures throw `ValidationException`, rendered as Laravel's 422 body:

```json
{
  "message": "The email field is required. (and 1 more error)",
  "errors": {
    "email": ["The email field is required."],
    "password": ["The password field must be at least 8 characters."]
  }
}
```

The default English messages are identical to Laravel 13's
`lang/en/validation.php` (checked by the conformance suite against the
upstream file). Indonesian ships as the second locale: set
`request.attributes['locale'] = 'id'` (for example in a middleware).

### Field names in messages

A message shows the first name it finds for its field:

1. the `attributes:` argument of `request.validate` (or the `attributes()`
   of a `FormRequest`);
2. the translation line `validation.attributes.<field>`, the `attributes`
   array of Laravel's `lang/<locale>/validation.php`, in the locale of the
   request and then in the fallback locale;
3. the field itself, with `_` shown as a space.

```dart
.withTranslations({
  'en': {
    'validation': {
      'attributes': {'email': 'email address', 'items.*.price': 'price'},
    },
  },
  'id': {
    'validation': {
      'attributes': {'email': 'alamat email', 'items.*.price': 'harga'},
    },
  },
})
```

For a field of a wildcard rule, both read the entry under the key of the
item (`items.0.price`) and, without one, the entry under the rule key
(`items.*.price`), unless the key of the item holds a dot: Laravel matches
the `*` of a rule key against no dot, so `items.*.price` does not name
`items.a.b.price`. A name that is empty or `'0'` counts as not given, as in
Laravel. The other field a rule names (`:other` of `same`, `:values` of
`required_with`, `:date` of `after`) is shown the same way. See
[Localization](localization.md) for registering lines.

The order is Laravel's, measured row by row in Laravel 13.44.1 (12.74.0
answers the same). These things differ:

- A key with `*` counts only when it is the rule key itself. Laravel
  matches every such key against the field.
- A line missing in the request's locale is taken from the fallback locale.
  Laravel reads the whole `attributes` array of one locale.
- The field itself is shown as written, with every `_` as a space:
  `firstName` stays `firstName` (Laravel: `first name`), and
  `items.0.first_name` of a wildcard rule is `items.0.first name` (Laravel
  shows it as written).
- A line that is not a string is shown as its text: a list as `[a, b]`,
  `true` as `true`. Laravel shows `true` as `1` and takes a list, `false`
  or a zero as no name.
- A JSON line (`lang/<locale>.json`) keyed `validation.attributes.<field>`
  names the field too. Laravel reads the keyed lines only.

The Flutter client that `dartisan client:flutter` generates checks input
with the names it was generated with: it does not read these lines, so its
message can name a field differently from the server's.

## Semantics locked to Laravel

- `nullable` stops the remaining rules when the value is `null`.
- A field that is absent and not `required` skips non-implicit rules;
  `sometimes` validates only when the key is present.
- `confirmed` looks for `{field}_confirmation`.
- `bail` stops at the first failure of a field.
- Nested data uses dot paths and `*` wildcards. A `*` also matches an
  empty key, reported as an empty segment (`.role` for `{"": {"role": …}}`),
  and a key that holds a dot or an asterisk as one key, reported with its
  dots as they are (`items.a.b.role` for `{"items": {"a.b": {"role": …}}}`);
  `validated()` keeps it as sent. A custom message of the rule key
  (`items.*.role.in`) does not apply to a key that holds a dot, as in
  Laravel; one of the field (`items.a.b.role.in`) does.
- A backslash before a dot makes the dot part of the key: the rule key
  `r'a\.b'` is the key `a.b` itself, not `b` below `a`, and so is a field that
  a rule names (`r'required_with:a\.b'`). Errors, `validated()`, custom messages
  and names have the key without the backslash (`'a.b.required'`). The accessors
  of `validated()` read it as the rule names it: `data.string(r'a\.b')`, where
  `data.string('a.b')` is `b` below `a`. So one `Field<String>(r'a\.b')` does for
  the rule, `data.field(k)`, its message (`k.on(...)`) and its name
  (`attributes: {k: ...}`).
- When several keys reach one field (`items.*.qty` and `items.0.qty`), their
  rules are the rules of that field together: `numeric` under one makes
  `max:5` under the other compare the number. In Laravel that holds when the
  key without `*` stands first; after `items.*.qty`, `items.0.qty` replaces
  its rules there.
- `validated()` gives what the rules name. An `array`, `list` or `map` with
  rules below it comes with the keys that have rules
  (`'user': 'array', 'user.name': 'string'` gives `user` with `name` alone);
  with no rule below it, whole. When none of those keys was sent, the parent is
  not there either. `array:name,email` names its keys, and a parent without one
  of these rules (`required` alone) comes whole; an `array` with rules below it
  is cut down to them also inside a parent that is given whole.
  `Validator.includeUnvalidatedArrayKeys()` in the `boot` of a provider gives
  such arrays whole.
- `validated()` keeps each level as it was sent: a JSON object stays a map
  with its keys (also when they are numbers), a list stays a list. Under an
  `array` rule, `list()` reads a map keyed `"0"`, `"1"`, ... in order as a
  list; any other map makes `list()` throw (a `500`), so give the field
  the `list` rule, which takes only a list, to answer `422`.

## More rules

- **Comparing:** `gt`, `gte`, `lt` and `lte` take a number when the value is
  numeric, or another field of the same type. Numbers compare as exact decimals.
- **Numbers:** `decimal:2` and `decimal:0,4`, `multiple_of:5`, `min_digits:3`,
  `max_digits:5`. `integer:strict` and `numeric:strict` refuse a number sent as
  a string (`'5'`), as every form and query field is.
- **Texts:** `alpha`, `alpha_num` and `alpha_dash` take the letters and digits of
  every script; `alpha:ascii`, `alpha_num:ascii` and `alpha_dash:ascii` take those
  of ASCII only. `url` takes `http` and `https` (Laravel: a long list of schemes),
  `url:https` or `url:ftp,sftp` the schemes named. `uuid` takes any UUID, the nil
  UUID and old GUIDs included; `uuid:4` one of that version (1 to 8), `uuid:0` the
  nil UUID and `uuid:max` the one of ones.
- **A parameter with a comma in it** stands in double quotes, as in Laravel:
  `in:"red, dark",blue`. A quote inside them is written twice.
- **A parameter that a rule does not know** (`alpha:asci`) is ignored, as in
  Laravel; `dartisan lint` reports it.
- **Bytes (Daravel):** `max_bytes:65535` (`Rules.string().maxBytes(65535)`)
  limits a string's length once UTF-8 encoded, for a column limited in bytes:
  a MySQL or MariaDB `TEXT` holds 65,535 bytes, and under `utf8mb4` a
  character takes 1 to 4. `max` counts characters, so `max:65535` lets
  through text the column refuses (*Data too long*, a `500` under strict
  mode) and `max:16383` refuses long ASCII text it would store. Other types
  pass: their own rules apply. The message names the limit as `:max`
  (*must not be greater than 65535 bytes*). Laravel has no such rule; an
  application there writes a custom one.
- **Conditions:** `required_with_all`, `required_without_all`,
  `required_if_accepted`, `present_if`, `prohibited_if`, `prohibited_unless`,
  `prohibits`.
- **Leaving a field out:** `exclude`, `exclude_if`, `exclude_unless`,
  `exclude_with`, `exclude_without`. The field is left out of `validated()`, the
  rules after it stop, and later rules see it as missing (Laravel's see it until
  the last one ran: `required_with:company` still asks there when `company` was
  excluded before it, and not here). So is an element of a
  list (`items.*` with `exclude_if`): the others keep their index, with `null` in
  its place. Fields are checked in the order you write them, so an exclude rule
  belongs before the rules it should stop. Laravel checks the keys with a `*`
  after all others: a rule for `items.*` written before `items` runs last there,
  and first here.
- **Arrays:** `array` accepts a JSON array or a JSON object, as Laravel's
  `array` accepts any PHP array; `array:name,email` allows only those keys (a
  list's keys are its indexes). `list` accepts only a JSON array and `map`
  (Daravel) only a JSON object. `min`, `max`, `between` and `size` count the
  items of either. `distinct` decides as Laravel 13 does: on `items.*.tags.*`
  it compares the tags of all items, and `1`, `1.0`, `'1.0'` and `true` are
  one value unless you write `distinct:strict`; `distinct:ignore_case` ignores
  case. `in_array:others.*` compares strictly (`1` is not `'1'`) with every
  value under the pattern, where a `*` takes any text, dots included. A data
  key that holds a dot is one key there, as in Laravel: `in_array:a.b` reads
  the key `b` of `a`, never a key `a.b`, which only a `*` reaches
  (`in_array:a*`), and `{"a.b": 1, "a": {"b": 2}}` gives both values to
  `in_array:*`. As in Laravel, `in_array` does not read an escaped dot
  (`a\.b`).
- **Dates:** `after`, `after_or_equal`, `before`, `before_or_equal` and
  `date_equals` compare the value with a date (`after:2026-01-01`), a relative
  date (`after_or_equal:today`) or another field (`after:start_date`), tried in
  that order when the rule runs, as Laravel does. A relative date is `now`,
  `today`, `midnight`, `tomorrow` or `yesterday` (the last four at midnight),
  `noon` (12:00), an offset such as `+1 day`, `-2 weeks`, `+3 hours` or
  `1 month ago` (seconds to years), or keywords with offsets (`today +1 week`,
  `tomorrow noon`), read as PHP's `strtotime` reads them: an offset moves the
  wall clock, so on a day the clocks change `+3 hours` from 00:30 is 03:30. It
  is counted from
  `Clock.now()`, so `freezeTime()` and `travel()` apply, in the local time zone
  of the process, the zone `DateTime.tryParse` gives `2026-01-01`;
  `APP_TIMEZONE` does not change it. A field named `today` is not read by
  `after:today`, as in Laravel, and a message shows a relative date as written
  (`after today`). `strtotime` reads more (`next monday`,
  `Friday 25 December 2026`); Daravel does not, and a parameter that is
  neither a date it reads nor a field in the input fails the rule. When such a
  parameter looks like a date, a warning is logged, once per parameter and for
  at most 256 parameters per isolate. It shows only the rule parameter (its
  first 100 characters, escaped), which holds input only if the rule was built
  from input. Build these rules from your own text, not from input: validate an
  input date with `date` and compare it in code. The value itself is still read by `DateTime.tryParse` only, so an input
  of `today` is not a date.
- **Others:** `timezone` or `timezone:Asia`. It also accepts old IANA aliases
  such as `Asia/Calcutta`, and not `per_country`.

Rules that need objects:

```dart
Rules.enum_(Status.values);
Rules.enum_(Status.values, only: [Status.draft], toValue: (s) => s.index);

Rules.unique('users', 'email').ignore(user.id);
Rules.unique('users', 'email').ignore(id, idColumn: 'staff_id');
Rules.unique('users', 'email').where((q) => q.whereNull('deleted_at'));
Rules.exists('billing.invoices', 'id').where((q) => q.where('open', true));

Rules.of(User.definition).unique(User.cols.email, ignore: user.id);
```

`Rules.of(Model.definition)` takes the table from the model and the column
from its `cols`, so a column of another model does not compile.

On a list (`items.*` with `unique` or `exists`), each item is one query,
as in Laravel. Bound the list with `max` (`'items': 'array|max:100'`) and
index the column checked. `exists` on a list value (`ids: [1, 3]`) is one
query for the whole list.

### Email modes and `active_url`

`email` takes Laravel's modes, `email:rfc,dns` or `Rules.email(rfc: true,
dns: true)`; every mode given must pass, and `rfc` applies when none is.

- `filter` and `filter_unicode` are PHP's `FILTER_VALIDATE_EMAIL` (with
  `FILTER_FLAG_EMAIL_UNICODE`), read in one pass over the address instead
  of with PHP's regex, which backtracks exponentially on some inputs; they
  are compared with PHP 8.3 on more than 3 800 addresses.
- `dns` checks the domain as Laravel's (egulias) `DNSCheckValidation`:
  reserved names (`test`, `example`, `localhost`, `local`, ...) and
  single-label domains fail, and the domain or one of its parent names needs
  an MX, A or AAAA record and no null MX. As in Laravel, `dns` alone checks
  no syntax: write `email:rfc,dns`.
- `rfc` (and plain `email`) is Laravel's RFC parser, a port of
  egulias/EmailValidator 4: quoted local parts, comments, domain literals
  and single-label domains (`a@b`) pass as in Laravel. `strict` is the same
  parser with no RFC warning allowed, so those forms fail it.
- `spoof` needs ICU, which Dart does not have: building the rules throws
  `UnsupportedError` (the first request that validates with it, a test, or
  OpenAPI generation), and `dartisan lint` reports it.

`active_url` passes when the URL's host has an A or AAAA record; an IP
address fails, as in Laravel. The host is the one PHP's `parse_url` gives,
looked up as written, as Laravel does: an internationalized host
(`bücher.de`) or a percent-escaped one is not converted, so it fails in
both, without a lookup here. `email:dns` does convert it (punycode), as
egulias does.

Both make the server look up a name the user sent. A lookup may take up to 2
seconds, and `email:dns` can need several one after the other, so put routes
that use them behind a rate limit. Lookups go through the `DnsResolver` bound in
the container (`SystemDnsResolver` by default); in tests, bind
`FakeDnsResolver` from `daravel_test`, Laravel's `fakeDnsLookups`. Two
differences from PHP: the system lookup also reads `/etc/hosts`; and on
Windows, which has no `/etc/resolv.conf` to ask for MX records, `dns` sees
A and AAAA only (a domain with only an MX fails, and a null MX goes unseen).

### The signed-in user: `current_password` and `can`

```dart
'current_password': Rules.required().currentPassword(), // or guard: 'api'
'tag': Rules.required().can('attach-tag', [post]),
```

`current_password` passes when the value is the password of the user
signed in on the guard (the default one without an argument); a guest
fails. `Rules.can` asks the gate whether the current user may perform the
ability with the arguments and then the value; as in Laravel, `null`,
`false`, `0`, `''`, `'0'` and empty lists are left out of the arguments.
Both work wherever an `Application` runs (a request, a job, a command,
`TestClient`, `app.run`); a bare `Validator` outside one throws a
`StateError` saying what to bind, rather than letting the value through.

Rules that depend on the input or on each element, as Laravel's `Rule::when`,
`Rule::unless`, `Rule::forEach` and `Rule::anyOf`:

```dart
'company': Rules.whenInput((input) => input['type'] == 'business', [
  Rules.required(),
  Rules.string(),
]),
'notes': Rules.when(
  isAdmin,
  [Rules.nullable()],
  otherwise: [Rules.prohibited()],
),
'items.*.qty': Rules.forEach(
  (item) =>
      item.value == 0 ? [Rules.integer(), Rules.min(1)] : [Rules.integer()],
),
'items.*': Rules.forEachNested(
  (item) => {
    'sku': [Rules.required()],
  },
),
'login': Rules.anyOf([
  [Rules.email()],
  [Rules.integer(), Rules.min(1)],
]),
```

A condition is decided once per validation, on the whole input (after
`prepare`). `forEachNested` validates keys of each element (`items.2.sku`),
and those keys are part of `validated()`. Each `anyOf` alternative is
validated on the value alone, as in Laravel: a rule inside it that names
another field does not see that field. A `forEach` that keeps returning
`forEach` stops with an error after `Validator.maxRuleNesting` (8) levels;
Laravel has no limit.

## Form requests

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#form-request -->
```dart
final class StorePostRequest extends FormRequest {
  const StorePostRequest();

  @override
  Map<String, Object> rules(Request request) => {
    'title': Rules.required().string().max(120),
    'body': Rules.nullable().string(),
    'published': Rules.sometimes().boolean(),
  };
}
```
<!-- /include -->

`await FormRequest.run(const StorePostRequest(), request)` runs
`authorize()` (403 when it returns `false`), then the rules, and returns the
validated data. `dart run bin/dartisan.dart make:request StorePostRequest`
creates one.

Declare it on the route instead:
`router.postValidated('/posts', const StorePostRequest(), posts.store)`
passes the validated input to the handler, and
`.validates(const StorePostRequest())` lets the handler read it with
`request.validated()`; see
[Routing](routing.md#declared-validation-and-responses).

### Typed input

`make:request` writes a typed request: each input is a `Field<T>`
constant, the rules are keyed by those fields, and the input type has one
typed getter per field.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#typed-request -->
```dart
final class StoreNoteRequest extends FormRequest<StoreNoteRequestInput> {
  const StoreNoteRequest();

  static const title = Field<String>('title');
  static const stars = Field<int?>('stars');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string(),
    stars: Rules.nullable().integer(),
  };
}

// <dartisan:input>
extension type const StoreNoteRequestInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StoreNoteRequest.title);
  int? get stars => _data.field(StoreNoteRequest.stars);

  Map<String, Object?> get typed => {'title': title, 'stars': stars};
}
// </dartisan:input>
```
<!-- /include -->

`await const StoreNoteRequest().validateRequest(request)` returns the typed
input (`input.stars` is an `int?`, converted from `'4'`).
`dart run bin/dartisan.dart request:sync` rewrites the `<dartisan:input>`
region after you add, rename or retype a field; `request:sync --check`
writes nothing and exits 1 when a region is out of date, for CI. Each
`static const x = Field<T>('key')` of the request class gets a getter,
however `dart format` wraps it. A `Field` it cannot write a getter for (no
type argument, a key that is not one string literal) is named with the
reason, and both `request:sync` and `--check` exit 1 until it is fixed. An
input type you declare yourself, without the region, is left as it is.

`request:sync` only reads and writes sources, so the global `dartisan`
runs it in the project's own `dartisan_cli` (`dart run
dartisan_cli:dartisan`) without compiling the application. It works while
the project does not compile, for example after you change a request to
`FormRequest<StoreNoteRequestInput>` before that type exists: `dartisan
request:sync` writes it, where `dart run bin/dartisan.dart request:sync`
first compiles the application and fails. Without the global `dartisan`,
run the same from the project directory:

```bash
dart run dartisan_cli:dartisan request:sync
```

which always works, as it compiles only `dartisan_cli`. (`model:sync` does
not compile the application either: see
[Database](database.md#syncing-models).)

`typed` holds every field by its input key, already converted to its
declared type. A field's type and its rules can still disagree (a
`Field<int>` with only `required`): validation passes and the getter
throws, a 500. `make:request` also writes a test that catches this, with
`daravel_test`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#typed-request-test -->
```dart
test('StoreNoteRequest reads every field as its declared type', () async {
  await expectFormRequestTyped(const StoreNoteRequest(), {
    'title': 'Hello',
    'stars': '4',
  }, read: (input) => input.typed);
});
```
<!-- /include -->

The test is as strong as its sample input: add one call per branch of an
optional rule (a `nullable` field sent and not). A failure names the
request, and the failed rules or the mistyped field, never the input
values.

## File uploads

`multipart/form-data` bodies are parsed as they arrive: fields become input
like a form, and each file is streamed to a temporary file (deleted after the
response) and appears as an `UploadedFile`. Names such as `photos[]` and
`user[avatar]` nest as in Laravel. The temporary file is in a directory of its
own (`daravel-upload-…` in the system's temporary directory), which on Linux
and macOS no other user of the machine can enter. A server that is killed
leaves those of its requests; the next one that starts deletes what is older
than a day.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#upload -->
```dart
router.post('/avatar', (request) async {
  final data = await request.validate({
    'avatar': Rules.required().image().max(2048),
  });
  final path = await data.file('avatar').store('avatars', disk: 'public');
  return {'url': Storage.disk('public').url(path)};
});
```
<!-- /include -->

- `request.file('avatar')` and `request.hasFile('photos')` read the uploads;
  `all()` includes them. `request.uploadedFiles()` gives every file that was
  sent, also one that no rule has looked at: take what you keep from the
  validated `data`.
- `UploadedFile`: `clientName`, `clientExtension`, `clientMimeType` (sent by
  the client, not trusted), `mimeType` and `extension` (detected from the
  content), `size`, `bytes()`, `text()`, `openRead()`, `hashName()`,
  `store(directory, disk:)` and `storeAs(directory, name, disk:)`.
- Rules, as in Laravel 12: `file`, `image` (jpg, jpeg, png, gif, bmp, webp;
  `image:allow_svg` adds SVG), `mimes:pdf,docx` (the extension of the
  detected type), `mimetypes:image/*`, `extensions:csv,txt` (the client's
  file name), and `min`, `max`, `size`, `between` in kilobytes. PHP files are
  refused unless `php` is listed.
- `dimensions:min_width=100,max_height=800,ratio=3/2` (or
  `Rules.dimensions(minWidth: 100, ratio: '3/2')`) reads the size from the
  image header as PHP's `getimagesize`, for PNG, GIF, JPEG, WebP and BMP; an
  SVG passes, as in Laravel. Only the first 256 KiB of the upload are read:
  a JPEG whose metadata is longer than that before the image has no size and
  fails, and so does any other format.
- Types are detected from the content (PDF, images, Office and OpenDocument
  files, archives, text), never from the file name: a text file named
  `photo.png` is not an image.
- An OLE2 compound file, the container of the binary Office formats, is
  typed by the streams at the root of its directory, as libmagic types
  it: a `Workbook` or `Book` stream makes it `application/vnd.ms-excel`
  (`xls`, so `mimes:xls` takes a legacy Excel workbook as in Laravel),
  `WordDocument` `application/msword` (`doc`), `PowerPoint Document`
  `application/vnd.ms-powerpoint` (`ppt`), and an `EncryptedPackage` (a
  password-protected `.xlsx` or `.docx`) `application/encrypted`. Any
  other OLE2 file, or one whose directory cannot be read, is
  `application/x-ole-storage`, which no extension matches. A stream of an
  embedded object does not count: a Word document holding a workbook is
  `doc`. The directory is read from the file when it lies past the first
  64 KiB, 128 sectors at most.
- Text is told from binary as PHP's `finfo` (libmagic) tells it, from the
  first 64 KiB: UTF-8 (with a character cut at 64 KiB), UTF-16 with a byte
  order mark, and 8-bit text such as Windows-1252, in which Excel on
  Windows saves a CSV, are text. A NUL, a DEL or a control character other
  than tab, line feed, carriage return, form feed, vertical tab, backspace,
  bell and escape makes a file `application/octet-stream`, so the usual
  executables, archives and binary Office files, whose first bytes hold
  such characters, are not text. A whole JSON object or array in the first
  64 KiB is `application/json` even with a DEL in a string, since libmagic
  tests JSON apart from text.
- Text is `text/csv` (`csv`), as libmagic in every PHP 8.2 to 8.5 build
  calls it, when its lines ended by a newline, up to the first ten, each
  hold the same number of commas outside double quotes, two or more, and
  there are at least three of them; lines after the tenth, and a last line
  without a newline, are not read. Other text is `text/plain` (`txt`), and
  an SVG, PDF, page, XML or JSON file keeps its own type. `mimes:csv` alone
  refuses a CSV separated by semicolons, of two columns or of fewer than
  three lines (some PHP builds call the last two CSV), and `mimes:txt` alone
  refuses a CSV, as in Laravel: `mimes:csv,txt` takes both.
- The body size limit of `BodyLimitsMiddleware` (50 MiB by default) covers
  uploads; a request also accepts at most 1 000 parts, fields and files counted
  together, and 20 files among them (`HTTP_MULTIPART_MAX_PARTS`,
  `HTTP_MULTIPART_MAX_FILES`).

In tests, send files with `client.post(uri, files: {...})` (or
`Request.fake(files: ...)`) and build them with `UploadedFile.fake`:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#upload-test -->
```dart
final response = await client.post(
  '/api/avatar',
  files: {
    'avatar': UploadedFile.fake.image('me.png', kilobytes: 120),
    'photos': [
      UploadedFile.fake.image('1.png'),
      UploadedFile.fake.image('2.gif'),
    ],
  },
);
response.assertOk();
```
<!-- /include -->

## Where Daravel differs from Laravel

### `ValidationException` is an `HttpException`

Laravel's `ValidationException` extends `Exception`. Daravel's extends
`HttpException` with status `422`, and it stays one throughout 1.x:
`catch (HttpException e)`, `e is HttpException` and a renderer or reporter
registered for `HttpException` receive validation failures too. Without a
renderer of your own, the answer is the compact 422 body shown above. To
handle validation failures apart from other HTTP errors, test for
`ValidationException` first, or register its renderer before the one for
`HttpException`: the first renderer that matches answers.

### `boolean` accepts more

Plain `boolean` passes `true`, `false`, `1`, `0`, `'1'` and `'0'`, as
Laravel does, and also `'true'`, `'false'`, `1.0` and `0.0`, which
Laravel rejects (a JSON `1.0` decodes to a double). `ValidatedData.boolean`,
`maybeBoolean` and `field` read each of them as the matching `bool`, and so
do rules that depend on the field: `required_if:flag,false` requires with
`flag=false` from a form. A payload validated by both frameworks therefore gets different answers for
those four values: send JSON `true` and `false`, or `1` and `0`. For
Laravel's exact list on plain `boolean`, write a custom `Rule`.

`boolean:strict` (`Rules.boolean(strict: true)`; `bool` is an alias of
`boolean`) passes only `true` and `false`, as Laravel does. Only a first
parameter `strict` counts, compared exactly, so `boolean:STRICT` and
`boolean:x,strict` are plain `boolean`. Daravel's rule parser trims every
parameter, so `boolean: strict` is strict here and not in Laravel. A form,
multipart or query value is always a string and never passes
`boolean:strict`; use plain `boolean` for form input.

### A value from the request is shown up to 255 characters

Where a message shows a value the request sent, Daravel shows at most 255
characters of it, followed by `...`; Laravel shows it whole. That value is
`:value` in the messages of `required_if`, `accepted_if`, `declined_if`,
`prohibited_if`, `missing_if` and `present_if` (the input of the other
field), and `:unexpected` in a custom message of `array_keys` (the keys
the rule does not allow, limited as one list). A value of 255 characters
or fewer is shown as Laravel shows it. One field can appear in the message
of every attribute that depends on it (`items.*.x` with
`required_if:plan,paid`), and the limit keeps the size of those messages
from growing with the length of that field.

A character is a Unicode code point: an emoji counts once and is never cut
in half, but a combining mark can be cut off from the character before it.
Laravel's `Str::limit` measures display width, where a wide character
(CJK, for one) counts two, and removes the whitespace at the end of what it
keeps; Daravel keeps those characters as they are.

What the developer writes into a rule is shown whole: `:values` of `in`,
`:min`, `:max`, `:date`, `:format`, and `:value` of `missing_unless` and
`present_unless` (the rule's own value). Attribute names are not limited.
The limit cannot be configured. To leave the value out, write a custom
message for the rule without `:value`
(`'x.required_if': 'A company needs a tax number.'`).

### What a rule takes

Compared with Laravel 12.75.0 rule by rule; these are meant, or known limits:

- **Numbers without `numeric` or `integer`:** a size rule (`min`, `max`,
  `size`, `between`, `gt` and the like) measures a JSON number by its value,
  and its message speaks of what was sent, a list of "items". Laravel measures
  the length of the number as text, so `min:1` takes `0` there, and writes
  "characters" unless the field has a rule for its type. Beside `array` or
  `list` the message is the one for items in both, unless `gt` and the like
  compare two numbers. `true`, `false` and `null` have no size here and fail
  such a rule. The bound of `min`, `max`, `size` and `between` is a Dart
  number, so about 16 of its digits count; Laravel compares all of them.
- **Text only:** `regex`, `not_regex`, `alpha_num`, `alpha_dash`, `json` and
  `encoding` refuse a JSON number, and `json` refuses `true`; Laravel reads
  them as text. `encoding` refuses
  null, a list and a map as well, which pass there. `integer` refuses
  `true`, which Laravel takes for `1`.
- **`bool`** is `boolean` in every way. In Laravel `required_if:flag,true` and
  the like know a field with the rule `boolean` alone as one: beside `bool` they
  compare `"1"` with the text `true`.
- **`exists` and `unique` of a list or map:** `exists` asks for every value of it,
  and refuses one that holds a list or a map. `unique` looks for the first value
  alone, as in Laravel: for a list, put it on the elements (`tags.*`). An empty
  one passes both. In Laravel an empty object is "already taken", and a list in a
  list is an error.
- **`exists` and `unique` of a JSON `1.0`**, which is how Dart writes a whole
  double, look for `1` on MySQL, and on PostgreSQL for a field with `integer` or
  `numeric`. Otherwise they look for `1.0`, which is what such a value becomes
  here in a column of texts. Laravel writes `1`, and looks for it.
- **`in`** compares the text PHP gives a value, as Laravel does: `true` is
  `1`, `false` is empty, and a JSON `1.0` is `1`. `in:true` takes `true` as
  well, which Laravel refuses. In the rules that count digits (`digits`,
  `decimal` and the like) a JSON `1.0` stays `1.0`; in PHP it is `1`.
- **The end of a text:** `$` in a `regex`, `decimal` and `url` do not take a
  line break after the last character. Those of PHP take one.
- **`url`** without schemes takes `http` and `https`. Its host and path are read as
  Dart's `Uri` reads them, which takes some that Laravel refuses
  (`http://a..b.com`, an emoji in the path).
- **Dates:** `date` reads ISO 8601; for another form use `date_format`. The
  value of `after`, `before`, `date_equals` and their kind has to be a date
  that Daravel reads, and so has the other field: Laravel lets `abc` pass
  `before:2026-01-01`. Only with `date_format` on the attribute is a field
  without a value not compared with, as in Laravel.
- **`uppercase`** takes `ß`, which has no upper case of one letter, and
  **`ascii`** takes control characters.
- **Messages:** `:index`, `:position` and `:ordinal-position` are not filled
  in. A rule that lists values and was given none (`starts_with:`) shows
  nothing in their place; Laravel shows "empty".
- **`validated()`** keeps the place of an element in a list: with a rule for
  `items.1` alone it gives `[null, …]`, where Laravel gives a map with the key
  `1`. A child that `exclude_if` or one of its kind leaves out does not open
  the rest of its parent, as it does in Laravel; `exclude` does. Nor does a
  rule below a second `*` that meets nothing: with `items.*` as `array` and
  `items.*.tags.*`, an item sent without `tags` loses its other keys here,
  while Laravel passes them on. The errors under a wildcard come in the order
  of the elements.
- **A key such as `a*b`** is that key. Only a whole part `*` is a wildcard.

### Placeholders are read from the template only

Daravel looks for the placeholders of a message in the text of its
template only: `:attribute` first, then each parameter of the rule in its
order. A name or a value put into the message is shown as written, even
when it holds text such as `:max`, and forms no placeholder with the text
next to it. Laravel replaces step by step over the whole message so far,
so such text inside a name or a value is replaced as well:

```dart
Validator(
  {'range': 50},
  {'range': 'integer|between:1,5'},
  attributes: {'range': 'Range (min:max)'},
)
```

Laravel 13 writes `The Range (min5) field must be between 1 and 5.`, and
Daravel `The Range (min:max) field must be between 1 and 5.`. This holds
for every template (a custom message, `lang/<locale>/validation.php`, the
built-in lines, those of `COMPAT_LARAVEL_VERSION`) and cannot be
configured. A message is the same as Laravel's when no name or value put
into it holds a colon and its template has no placeholder right after a
colon (`::attribute`) or after a colon and text without a space
(`:val:attribute`); no built-in line has one. To show the values of a
rule, write them in the message:
`messages: {'range.between': 'The range (:min to :max) is not met.'}`.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Validator::make($data, $rules)` | `Validator(data, rules)` | `Validator` |  |
| `$validator->fails()` | `await validator.fails()` | `Validator.fails` |  |
| `'date_format:Y-m-d'` | `'date_format:Y-m-d' or Rules.dateFormat(['M d, Y'])` | `DateFormatRule` | createFromFormat('!' . $format) and the value must format back exactly, as Laravel. |
| `'exclude_if:type,free'` | same string, or Rules.excludeIf('type', ['free']) | `Rules.excludeIf` |  |
| `'prohibited_if:a,b' / 'prohibits:a' / 'required_with_all:a,b'` | same strings | `Rules.prohibitedIf` |  |
| `['required', 'email', 'max:255']` | `Rules.required().email().max(255)` | `RuleBuilder` | Chained rule objects, checked by the compiler. |
| `'accepted' / 'accepted_if:plan,paid' / 'declined' / 'declined_if:plan,paid'` | the same strings, or Rules.accepted() / acceptedIf('plan', ['paid']) / declined() / declinedIf(...) | `AcceptanceRule` |  |
