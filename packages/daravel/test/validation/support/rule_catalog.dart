import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart' show FakeDnsResolver;

/// Builders with no string form, in Laravel as here (`Rule::enum`, a
/// closure, `Rule::when`/`unless`/`forEach`/`anyOf`/`can`), by the name
/// of the rule each one builds. With the string names of
/// `InvalidValidationRule.knownRules` they are the registry of rules.
const Set<String> objectOnlyRules = <String>{
  'enum',
  'custom',
  'when',
  'unless',
  'for_each',
  'any_of',
  'can',
};

/// What a rule needs besides the input to run.
enum Need {
  /// A database connection in the container (`unique`, `exists`).
  database,

  /// An uploaded file as its value (`file`, `image`, `mimes`, ...).
  upload,

  /// A DNS resolver in the container (`email` with `dns`, `active_url`).
  dns,

  /// The services that answer for the signed-in user (`current_password`,
  /// `can`).
  auth,
}

/// The rule key every [RuleCase] is written for: its rule runs on [field]
/// of each item, and names the item's other fields as `items.*.b` and
/// `items.*.c`.
const String ruleKey = 'items.*.v';

/// The field of an item that the rule of a [RuleCase] runs on.
const String field = 'v';

/// The value of a [RuleCase] that leaves [field] out of the item.
const Object absent = _Absent();

final class _Absent {
  const _Absent();
}

/// One rule of the registry as a test can run it on any number of items:
/// the rule with valid arguments, a value that passes it for each item,
/// and what else the item and the input must hold for it to pass.
final class RuleCase {
  /// [rule] under [ruleKey], with the values and fields it passes on.
  RuleCase(
    this.rule, {
    this.value = _text,
    this.others = _none,
    this.root = _nothing,
    this.long,
    this.needs = const <Need>{},
  });

  /// The rule: a string of the rule DSL, a [Rule], or a list of those.
  final Object rule;

  /// The value of [field] in item `i` that passes the rule, or [absent].
  final Object? Function(int i) value;

  /// The other fields of item `i`, whose [field] holds `value`: what a
  /// dependent rule compares with (`b`, `c`, `v_confirmation`).
  final Map<String, Object?> Function(int i, Object? value) others;

  /// What the input holds beside the `n` items (the list `in_array` looks
  /// in).
  final Map<String, Object?> Function(int n) root;

  /// A value of [field] of the given length, for a rule whose work can
  /// grow with its value: a string of that many characters, or a list or
  /// map of that many entries. It need not pass: a rule reads a value
  /// before it refuses it. Null for a rule whose value has no length (a
  /// bool, an uploaded file, a field left out).
  final Object? Function(int length)? long;

  /// What the rule needs besides the input.
  final Set<Need> needs;

  /// The rule as the entries of a rule list.
  List<Object> get rules => switch (rule) {
    final List<Object?> list => list.cast<Object>(),
    final single => [single],
  };

  /// Item `i`: its [field] ([value] unless [held] is given) and its other
  /// fields.
  Map<String, Object?> item(int i, {Object? held = absent}) {
    final own = identical(held, absent) ? value(i) : held;
    return {
      if (!identical(own, absent)) field: own,
      ...others(i, identical(own, absent) ? null : own),
    };
  }
}

Object? _text(int i) => 'v$i';
Map<String, Object?> _none(int i, Object? value) => const {};
Map<String, Object?> _nothing(int n) => const {};
Object? _null(int i) => null;
Object? _absent(int i) => absent;

String _letters(int length) => 'a' * length;
String _digits(int length) => '1' * length;
List<Object?> _list(int length) => List<Object?>.filled(length, 1);
Map<String, Object?> _map(int length) => {
  'a': 'x',
  for (var i = 1; i < length; i++) 'k$i': 1,
};

/// The other field `b` holding [value] in every item.
Map<String, Object?> Function(int, Object?) _b(Object? value) =>
    (i, _) => {'b': value};

/// The other fields `b` and `c`, both filled.
Map<String, Object?> _bAndC(int i, Object? value) => {'b': 'x', 'c': 'y'};

/// The table and column `unique` and `exists` read, and the value its row
/// `i` holds; [RuleEnvironment.start] fills it.
const String rulesTable = 'linearity_rows';

/// The column of [rulesTable] the rules look in.
const String rulesColumn = 'code';

/// The value row `i` of [rulesTable] holds.
String rowCode(int i) => 'row$i';

enum _Status { draft, published }

final UploadedFile _png = UploadedFile.fake.image('photo.png');
final UploadedFile _pdf = UploadedFile.fromBytes(
  utf8.encode('%PDF-1.7\n'),
  name: 'report.pdf',
);
Object? _image(int i) => _png;

/// Every rule of the registry (the string names of
/// `InvalidValidationRule.knownRules` and [objectOnlyRules]) as a
/// [RuleCase], by its name. A test that runs over the registry reads its
/// rules from here, so a rule added to the registry without an entry is
/// seen at once.
Map<String, RuleCase> ruleCatalog() => {
  // Markers and presence.
  'required': RuleCase('required', long: _letters),
  'nullable': RuleCase(
    'nullable|string',
    value: (i) => i.isEven ? null : 'v$i',
    long: _letters,
  ),
  'sometimes': RuleCase('sometimes|string', long: _letters),
  'bail': RuleCase('bail|string', long: _letters),
  'present': RuleCase('present', long: _letters),
  'filled': RuleCase('filled', long: _letters),
  'prohibited': RuleCase('prohibited', value: _null),
  'accepted': RuleCase('accepted', value: (i) => 'yes', long: _letters),
  'accepted_if': RuleCase(
    'accepted_if:items.*.b,x',
    value: (i) => 'yes',
    others: _b('x'),
    long: _letters,
  ),
  'declined': RuleCase('declined', value: (i) => 'no', long: _letters),
  'declined_if': RuleCase(
    'declined_if:items.*.b,x',
    value: (i) => 'no',
    others: _b('x'),
    long: _letters,
  ),
  'required_if': RuleCase(
    'required_if:items.*.b,x',
    others: _b('x'),
    long: _letters,
  ),
  'required_unless': RuleCase(
    'required_unless:items.*.b,x',
    others: _b('y'),
    long: _letters,
  ),
  'required_with': RuleCase(
    'required_with:items.*.b',
    others: _b('x'),
    long: _letters,
  ),
  'required_without': RuleCase('required_without:items.*.b', long: _letters),
  'required_with_all': RuleCase(
    'required_with_all:items.*.b,items.*.c',
    others: _bAndC,
    long: _letters,
  ),
  'required_without_all': RuleCase(
    'required_without_all:items.*.b,items.*.c',
    long: _letters,
  ),
  'required_if_accepted': RuleCase(
    'required_if_accepted:items.*.b',
    others: _b('yes'),
    long: _letters,
  ),
  'required_if_declined': RuleCase(
    'required_if_declined:items.*.b',
    others: _b('no'),
    long: _letters,
  ),
  'present_if': RuleCase(
    'present_if:items.*.b,x',
    others: _b('x'),
    long: _letters,
  ),
  'present_unless': RuleCase(
    'present_unless:items.*.b,x',
    others: _b('y'),
    long: _letters,
  ),
  'present_with': RuleCase(
    'present_with:items.*.b',
    others: _b('x'),
    long: _letters,
  ),
  'present_with_all': RuleCase(
    'present_with_all:items.*.b,items.*.c',
    others: _bAndC,
    long: _letters,
  ),
  // The `prohibited` forms are not implicit: they run on a value that is
  // there, and pass a null one.
  'prohibited_if': RuleCase(
    'prohibited_if:items.*.b,x',
    value: _null,
    others: _b('x'),
  ),
  'prohibited_unless': RuleCase(
    'prohibited_unless:items.*.b,x',
    value: _null,
    others: _b('y'),
  ),
  'prohibits': RuleCase('prohibits:items.*.b', long: _letters),
  'prohibited_if_accepted': RuleCase(
    'prohibited_if_accepted:items.*.b',
    value: _null,
    others: _b('yes'),
  ),
  'prohibited_if_declined': RuleCase(
    'prohibited_if_declined:items.*.b',
    value: _null,
    others: _b('no'),
  ),
  'missing': RuleCase('missing', value: _absent),
  'missing_if': RuleCase(
    'missing_if:items.*.b,x',
    value: _absent,
    others: _b('x'),
  ),
  'missing_unless': RuleCase(
    'missing_unless:items.*.b,x',
    value: _absent,
    others: _b('y'),
  ),
  'missing_with': RuleCase(
    'missing_with:items.*.b',
    value: _absent,
    others: _b('x'),
  ),
  'missing_with_all': RuleCase(
    'missing_with_all:items.*.b,items.*.c',
    value: _absent,
    others: _bAndC,
  ),
  // The conditional `exclude` forms leave every second item out and keep
  // the others, so both of their outcomes run.
  'exclude': RuleCase('exclude', long: _letters),
  'exclude_if': RuleCase(
    'exclude_if:items.*.b,x',
    others: (i, _) => {'b': i.isOdd ? 'x' : 'y'},
    long: _letters,
  ),
  'exclude_unless': RuleCase(
    'exclude_unless:items.*.b,x',
    others: (i, _) => {'b': i.isOdd ? 'y' : 'x'},
    long: _letters,
  ),
  'exclude_with': RuleCase(
    'exclude_with:items.*.b',
    others: (i, _) => {if (i.isOdd) 'b': 'x'},
    long: _letters,
  ),
  'exclude_without': RuleCase(
    'exclude_without:items.*.b',
    others: (i, _) => {if (i.isEven) 'b': 'x'},
    long: _letters,
  ),

  // Types.
  'string': RuleCase('string', long: _letters),
  'integer': RuleCase('integer', value: (i) => i, long: _digits),
  'int': RuleCase('int', value: (i) => '$i', long: _digits),
  'numeric': RuleCase('numeric', value: (i) => i + 0.5, long: _digits),
  'boolean': RuleCase('boolean', value: (i) => i.isEven),
  'bool': RuleCase('bool', value: (i) => i.isEven ? '1' : '0'),
  'array': RuleCase('array', value: (i) => [i, 'a'], long: _list),
  'list': RuleCase('list', value: (i) => [i, 'a'], long: _list),
  'map': RuleCase('map', value: (i) => {'a': i}, long: _map),
  'object': RuleCase('object', value: (i) => {'a': i}, long: _map),

  // Formats.
  'email': RuleCase(
    'email:rfc,strict,dns,filter,filter_unicode',
    value: (i) => 'user$i@example.com',
    long: (length) => '${'a' * length}@example.com',
    needs: {Need.dns},
  ),
  'url': RuleCase(
    'url',
    value: (i) => 'https://example.com/p/$i',
    long: (length) => 'https://example.com/${'a' * length}',
  ),
  'active_url': RuleCase(
    'active_url',
    value: (i) => 'https://example.com/p/$i',
    long: (length) => 'https://example.com/${'a' * length}',
    needs: {Need.dns},
  ),
  'uuid': RuleCase(
    'uuid',
    value: (i) =>
        '00000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}',
    long: (length) => '00000000-0000-4000-8000-${'0' * length}',
  ),
  'ulid': RuleCase(
    'ulid',
    value: (i) => '01ARZ3NDEKTSV4RRFFQ69G5FAV',
    long: (length) => '0${'A' * length}',
  ),
  'ip': RuleCase(
    'ip',
    value: (i) => i.isEven ? '10.0.${i ~/ 250}.${i % 250}' : '2001:db8::$i',
    long: (length) => '10.0.0.${'1' * length}',
  ),
  'ipv4': RuleCase(
    'ipv4',
    value: (i) => '10.0.${i ~/ 250}.${i % 250}',
    long: (length) => '10.0.0.${'1' * length}',
  ),
  'ipv6': RuleCase(
    'ipv6',
    value: (i) => '2001:db8::${i.toRadixString(16)}',
    long: (length) => '2001:db8::${'1' * length}',
  ),
  'json': RuleCase(
    'json',
    value: (i) => '{"a":$i}',
    long: (length) => '[${'1,' * (length ~/ 2)}1]',
  ),
  'alpha': RuleCase('alpha', value: (i) => 'abc', long: _letters),
  'alpha_num': RuleCase('alpha_num', long: _letters),
  'alpha_dash': RuleCase('alpha_dash', value: (i) => 'a-b_$i', long: _letters),
  'ascii': RuleCase('ascii', value: (i) => 'plain $i', long: _letters),
  'lowercase': RuleCase('lowercase', long: _letters),
  'uppercase': RuleCase(
    'uppercase',
    value: (i) => 'V$i',
    long: (length) => 'A' * length,
  ),
  'regex': RuleCase(r'regex:/^[a-z]+[0-9]*$/', long: _letters),
  'not_regex': RuleCase(r'not_regex:/^[0-9]+$/', long: _letters),
  'hex_color': RuleCase(
    'hex_color',
    value: (i) => '#${i.toRadixString(16).padLeft(6, '0')}',
    long: (length) => '#${'a' * length}',
  ),
  'mac_address': RuleCase(
    'mac_address',
    value: (i) => '00:1a:2b:3c:4d:5e',
    long: (length) => '00:1a:2b:3c:4d:5e${':5e' * (length ~/ 3)}',
  ),
  'encoding': RuleCase('encoding:UTF-8', long: _letters),
  'base64': RuleCase(
    'base64',
    value: (i) => base64Encode(utf8.encode('value $i')),
    long: (length) => 'YWFh' * (length ~/ 4),
  ),
  'timezone': RuleCase(
    'timezone',
    value: (i) => 'Asia/Makassar',
    long: (length) => 'Asia/${'a' * length}',
  ),
  'password': RuleCase(
    Rules.password(
      letters: true,
      mixedCase: true,
      numbers: true,
      symbols: true,
    ),
    value: (i) => 'Passw0rd-$i',
    long: (length) => 'Passw0rd-${'a' * length}',
  ),

  // Sizes and numbers.
  'min': RuleCase('min:1', long: _letters),
  'max': RuleCase('max:20', long: _letters),
  'between': RuleCase('between:1,20', long: _letters),
  'size': RuleCase('size:2', value: (i) => 'ab', long: _letters),
  'digits': RuleCase(
    'digits:3',
    value: (i) => '${100 + i % 900}',
    long: _digits,
  ),
  'digits_between': RuleCase(
    'digits_between:1,6',
    value: (i) => '$i',
    long: _digits,
  ),
  'min_digits': RuleCase('min_digits:1', value: (i) => i, long: _digits),
  'max_digits': RuleCase('max_digits:6', value: (i) => i, long: _digits),
  'max_bytes': RuleCase('max_bytes:64', long: _letters),
  'decimal': RuleCase(
    'decimal:2',
    value: (i) => '$i.50',
    long: (length) => '${'1' * length}.50',
  ),
  'multiple_of': RuleCase(
    'multiple_of:5',
    value: (i) => i * 5,
    long: (length) => '${'1' * length}5',
  ),
  'gt': RuleCase(
    'gt:items.*.b',
    value: (i) => i + 1,
    others: (i, _) => {'b': i},
    long: (length) => '2${'1' * length}',
  ),
  'gte': RuleCase(
    'gte:items.*.b',
    value: (i) => i,
    others: (i, _) => {'b': i},
    long: (length) => '2${'1' * length}',
  ),
  'lt': RuleCase(
    'lt:items.*.b',
    value: (i) => i,
    others: (i, _) => {'b': i + 1},
    long: (length) => '-2${'1' * length}',
  ),
  'lte': RuleCase(
    'lte:items.*.b',
    value: (i) => i,
    others: (i, _) => {'b': i},
    long: (length) => '-2${'1' * length}',
  ),

  // Dates.
  'date': RuleCase(
    'date',
    value: (i) => '2026-01-${'${1 + i % 28}'.padLeft(2, '0')}',
    long: (length) => '2026-01-01T00:00:00.${'0' * length}',
  ),
  'date_format': RuleCase(
    'date_format:Y-m-d',
    value: (i) => '2026-01-${'${1 + i % 28}'.padLeft(2, '0')}',
    long: (length) => '2026-01-${'0' * length}',
  ),
  'date_equals': RuleCase(
    'date_equals:items.*.b',
    value: (i) => '2026-01-01',
    others: _b('2026-01-01'),
    long: (length) => '2026-01-01T00:00:00.${'0' * length}',
  ),
  'after': RuleCase(
    'after:items.*.b',
    value: (i) => '2026-02-01',
    others: _b('2026-01-01'),
    long: (length) => '2026-02-01T00:00:00.${'0' * length}',
  ),
  'after_or_equal': RuleCase(
    'after_or_equal:items.*.b',
    value: (i) => '2026-01-01',
    others: _b('2026-01-01'),
    long: (length) => '2026-02-01T00:00:00.${'0' * length}',
  ),
  'before': RuleCase(
    'before:items.*.b',
    value: (i) => '2026-01-01',
    others: _b('2026-02-01'),
    long: (length) => '2026-01-01T00:00:00.${'0' * length}',
  ),
  'before_or_equal': RuleCase(
    'before_or_equal:items.*.b',
    value: (i) => '2026-01-01',
    others: _b('2026-01-01'),
    long: (length) => '2026-01-01T00:00:00.${'0' * length}',
  ),

  // Sets and comparisons with other fields.
  'in': RuleCase(
    'in:x,y',
    value: (i) => i.isEven ? 'x' : 'y',
    long: (length) => 'x' * length,
  ),
  'not_in': RuleCase('not_in:x,y', long: (length) => 'x' * length),
  'distinct': RuleCase('distinct', long: _letters),
  'confirmed': RuleCase(
    'confirmed',
    others: (i, value) => {'${field}_confirmation': value},
    long: _letters,
  ),
  'same': RuleCase(
    'same:items.*.b',
    others: (i, value) => {'b': value},
    long: _letters,
  ),
  'different': RuleCase(
    'different:items.*.b,items.*.c',
    others: (i, value) => {'b': '$value-b', 'c': i},
    long: _letters,
  ),
  'starts_with': RuleCase('starts_with:v,w', long: (length) => 'v' * length),
  'ends_with': RuleCase(
    'ends_with:y,z',
    value: (i) => 'v${i}z',
    long: (length) => 'z' * length,
  ),
  'doesnt_start_with': RuleCase('doesnt_start_with:x,y', long: _letters),
  'doesnt_end_with': RuleCase('doesnt_end_with:x,y', long: _letters),
  'contains': RuleCase(
    'contains:x,y',
    value: (i) => ['x', 'y', i],
    long: (length) => ['x', 'y', ..._list(length)],
  ),
  'doesnt_contain': RuleCase(
    'doesnt_contain:x,y',
    value: (i) => ['a', i],
    long: _list,
  ),
  'in_array': RuleCase(
    'in_array:allowed.*',
    value: (i) => i,
    root: (n) => {
      'allowed': [for (var i = 0; i < n; i++) i],
    },
    long: _letters,
  ),
  'in_array_keys': RuleCase(
    'in_array_keys:a,b',
    value: (i) => {'a': i, 'z': 1},
    long: _map,
  ),
  'array_keys': RuleCase('array_keys:a,b', value: (i) => {'a': i}, long: _map),
  'required_array_keys': RuleCase(
    'required_array_keys:a',
    value: (i) => {'a': i, 'z': 1},
    long: _map,
  ),

  // The database.
  'unique': RuleCase(
    'unique:$rulesTable,$rulesColumn',
    value: (i) => 'free$i',
    long: _letters,
    needs: {Need.database},
  ),
  'exists': RuleCase(
    'exists:$rulesTable,$rulesColumn',
    value: rowCode,
    long: (length) => [for (var i = 0; i < length; i++) rowCode(i)],
    needs: {Need.database},
  ),

  // Uploaded files.
  'file': RuleCase('file', value: _image, needs: {Need.upload}),
  'image': RuleCase('image', value: _image, needs: {Need.upload}),
  'mimes': RuleCase('mimes:pdf', value: (i) => _pdf, needs: {Need.upload}),
  'mimetypes': RuleCase(
    'mimetypes:image/png',
    value: _image,
    needs: {Need.upload},
  ),
  'extensions': RuleCase('extensions:png', value: _image, needs: {Need.upload}),
  'dimensions': RuleCase(
    'dimensions:min_width=1,ratio=1/1',
    value: _image,
    needs: {Need.upload},
  ),

  // The signed-in user.
  'current_password': RuleCase(
    'current_password',
    value: (i) => 'secret',
    long: _letters,
    needs: {Need.auth},
  ),
  'can': RuleCase(Rules.can('update'), needs: {Need.auth}),

  // Rules with no string form. Where a rule has two builders (`when` and
  // `whenInput`, `forEach` and `forEachNested`, `anyOf` and `anyOfKeyed`),
  // both are in the list.
  'enum': RuleCase(
    Rules.enum_(_Status.values),
    value: (i) => _Status.values[i % 2].name,
    long: (length) => _Status.draft.name * length,
  ),
  'custom': RuleCase(
    Rules.custom((ValidationContext c) => c.value is String ? null : 'text'),
    long: _letters,
  ),
  'when': RuleCase([
    Rules.when(true, [Rules.string()]),
    Rules.whenInput((input) => input.containsKey('items'), [Rules.max(20)]),
  ], long: _letters),
  'unless': RuleCase([
    Rules.unless(false, [Rules.string()]),
    Rules.unlessInput((input) => input.isEmpty, [Rules.max(20)]),
  ], long: _letters),
  'for_each': RuleCase(
    [
      Rules.forEach((item) => [Rules.map()]),
      Rules.forEachNested(
        (item) => {
          'a': [Rules.string()],
        },
      ),
    ],
    value: (i) => {'a': 'x$i'},
    long: _map,
  ),
  'any_of': RuleCase(
    [
      Rules.anyOf([
        [Rules.integer()],
        [Rules.map()],
      ]),
      Rules.anyOfKeyed([
        {
          'a': [Rules.integer()],
        },
        {
          'a': [Rules.string()],
        },
      ]),
    ],
    value: (i) => {'a': 'x$i'},
    long: _map,
  ),
};

/// What the rules of [ruleCatalog] need around them, in one container: a
/// SQLite database in memory holding [rulesTable], a resolver that answers
/// without the network, and stand-ins for the services of the signed-in
/// user. An uploaded file is a value, built in memory by the catalogue.
final class RuleEnvironment {
  RuleEnvironment._(this.container, this._database);

  /// The environment, its table filled with [rows] rows ([rowCode]).
  static Future<RuleEnvironment> start({required int rows}) async {
    final database = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    await (await database.executor()).execute(
      'CREATE TABLE $rulesTable ($rulesColumn TEXT PRIMARY KEY)',
    );
    const chunk = 200;
    for (var from = 0; from < rows; from += chunk) {
      await database.table(rulesTable).insert([
        for (var i = from; i < rows && i < from + chunk; i++)
          {rulesColumn: rowCode(i)},
      ]);
    }
    final container = Container()
      ..instance<DatabaseManager>(database)
      ..instance<DnsResolver>(FakeDnsResolver())
      ..instance<CurrentPasswordVerifier>(const _Verifier())
      ..instance<AbilityChecker>(const _Checker());
    return RuleEnvironment._(container, database);
  }

  /// The container to validate with.
  final Container container;
  final DatabaseManager _database;

  /// The needs an environment meets: a database, a resolver and the
  /// signed-in user by its container, an upload by the catalogue's own
  /// values.
  static const Set<Need> provides = {
    Need.database,
    Need.upload,
    Need.dns,
    Need.auth,
  };

  /// Closes the database.
  Future<void> close() => _database.closeAll();
}

final class _Verifier implements CurrentPasswordVerifier {
  const _Verifier();

  @override
  Future<bool> verify(String password, {String? guard}) async =>
      password == 'secret';
}

final class _Checker implements AbilityChecker {
  const _Checker();

  @override
  Future<bool> allows(String ability, List<Object?> arguments) async => true;
}
