import 'package:meta/meta.dart';

import '../database/query/query_builder.dart';
import 'rule_builder.dart';
import 'rule.dart';
import 'rule_names.dart';
import 'rules.dart';

/// Parses Laravel's string rule DSL (`'required|email|max:255'`) into
/// [Rule] objects (ADR-020). Parsing happens once at definition time and
/// unknown rules throw immediately, so typos surface at boot or in tests,
/// never in a request.
abstract final class RuleParser {
  /// Parses a rule map whose values are DSL strings, `List<Rule>` or mixed
  /// lists of rules and DSL strings.
  static Map<String, List<Rule>> parseMap(Map<String, Object> rules) => {
    for (final entry in rules.entries) entry.key: parseValue(entry.value),
  };

  /// Parses a single value (`String` DSL, `Rule`, a `RuleBuilder` chain or a
  /// `List<Object>` of those).
  static List<Rule> parseValue(Object value) => switch (value) {
    String() => parse(value),
    Rule() => [value],
    RuleBuilder() => value.toList(),
    List<Object?>() => [
      for (final item in value)
        ...switch (item) {
          String() when item.contains('|') && _onePattern.hasMatch(item) => [
            parseOne(item.trim()),
          ],
          String() => parse(item),
          Rule() => [item],
          RuleBuilder() => item.toList(),
          _ => throw ArgumentError.value(
            item,
            'rules',
            'Expected a Rule or DSL string',
          ),
        },
    ],
    _ => throw ArgumentError.value(
      value,
      'rules',
      'Expected a String, Rule or List',
    ),
  };

  /// A text of a list that is one `regex:/…/` or `not_regex:/…/` and nothing
  /// more: the first `/` that is not escaped ends the pattern. Its `|` are
  /// the pattern's, as in Laravel, which asks for a list for that reason.
  static final RegExp _onePattern = RegExp(
    r'^\s*(?:not_)?regex:/(?:[^/\\]|\\.)*/[A-Za-z]*\s*$',
    dotAll: true,
  );

  /// Parses `'required|email|max:255|in:a,b'`.
  static List<Rule> parse(String dsl) {
    final kept = _kept[dsl];
    if (kept != null) {
      final (parts, all, _) = kept;
      return all != null
          ? all.toList()
          : [for (final (segment, rule) in parts) rule ?? parseOne(segment)];
    }
    final segments = [
      for (final part in dsl.split('|'))
        if (part.trim().isNotEmpty) part.trim(),
    ];
    final rules = [for (final segment in segments) parseOne(segment)];
    if (dsl.length <= _longestKept) {
      if (_kept.length == _mostKept) {
        _kept.remove(_kept.keys.first);
      }
      final parts = [
        for (final (i, segment) in segments.indexed)
          (
            segment,
            segment == 'url' || _unchanging.contains(segment.split(':').first)
                ? rules[i]
                : null,
          ),
      ];
      _kept[dsl] = (
        parts,
        parts.every((part) => part.$2 != null) ? List.of(rules) : null,
        segments.every(_isForPlan),
      );
    }
    return rules;
  }

  /// The parts of a text parsed before, each with its rule when that is one
  /// of the [_unchanging], and the list of them when all are: the same few
  /// texts come with every request, and a rule holds nothing of the request
  /// it ran for. Bounded, as a text can have a value of the request in it
  /// (`unique:users,email,7`). Last, whether a `RulePlan` can have them all.
  static final Map<String, (List<(String, Rule?)>, List<Rule>?, bool)> _kept =
      {};

  /// The rules with nothing in them that can be changed, so that one can
  /// serve every request. Any other has a list, a map or a set of its
  /// arguments (`in:a,b`), which is its caller's to change: it is made anew.
  /// `url` is one of them only without schemes.
  static const Set<String> _unchanging = {
    'required', 'nullable', 'sometimes', 'bail', 'present', 'filled', //
    'prohibited', 'missing', 'exclude', 'string',
    'integer', 'int', 'numeric', 'boolean', 'bool', 'list', 'uuid',
    'ulid', 'ip', 'ipv4', 'ipv6', 'json', 'alpha', 'alpha_num', 'alpha_dash',
    'ascii', 'lowercase', 'uppercase', 'hex_color', 'mac_address', 'base64',
    'date', 'min', 'max', 'between', 'size', 'digits', 'digits_between',
    'min_digits', 'max_digits', 'max_bytes', 'decimal', 'gt', 'gte', 'lt',
    'lte', 'confirmed',
  };

  /// The rules of [dsl] for a `RulePlan`, which nobody else gets to see: null
  /// when [parse] does not keep it, or one of them is none for a plan. Those
  /// with a list of arguments are made for the plan alone.
  @internal
  static List<Rule>? keptForPlan(String dsl) {
    final kept = _kept[dsl];
    if (kept == null || !kept.$3) {
      return null;
    }
    return [for (final (segment, rule) in kept.$1) rule ?? parseOne(segment)];
  }

  /// Whether the rule of [segment] does nothing but look at the input: the
  /// [_unchanging] but for `exclude`, which changes it, some with a list of
  /// arguments, and those that [waits].
  static bool _isForPlan(String segment) {
    final name = segment.split(':').first;
    return name != 'exclude' &&
        (_unchanging.contains(name) ||
            _looking.contains(name) ||
            _waiting.contains(name));
  }

  /// Whether [rule], one of a plan, asks somebody else than the input, or
  /// gives a future: it is run once and never again to find its error.
  @internal
  static bool waits(Rule rule) => _waiting.contains(rule.name);

  static const Set<String> _waiting = {'exists', 'unique', 'email'};

  static const Set<String> _looking = {
    'in', 'not_in', 'array', 'map', 'object', 'starts_with', 'ends_with', //
    'url',
  };
  static const int _mostKept = 512;
  static const int _longestKept = 512;

  /// The arguments of [text], which are read as Laravel's `str_getcsv` reads
  /// them, but trimmed: one in double quotes may hold a comma, and a quote
  /// written twice (`in:"a,b","5"""`), and is taken as it is.
  static List<String> _arguments(String text) {
    if (!text.contains('"')) {
      return [for (final part in text.split(',')) part.trim()];
    }
    final arguments = <String>[];
    var at = 0;
    while (true) {
      final quote = _quote.matchAsPrefix(text, at);
      final argument = StringBuffer();
      if (quote != null) {
        at = quote.end;
        while (at < text.length) {
          final char = text[at++];
          if (char == '"') {
            if (!text.startsWith('"', at)) {
              break;
            }
            at++;
          } else if (char == r'\' && at < text.length) {
            // As PHP: what follows is no end of the text, and both stay.
            argument.write(char);
            argument.write(text[at++]);
            continue;
          }
          argument.write(char);
        }
      }
      final comma = text.indexOf(',', at);
      final rest = text.substring(at, comma < 0 ? text.length : comma);
      arguments.add(quote == null ? rest.trim() : '$argument$rest');
      if (comma < 0) {
        return arguments;
      }
      at = comma + 1;
    }
  }

  static final RegExp _quote = RegExp(r'\s*"');

  /// Parses one `name[:arg,arg]` segment.
  static Rule parseOne(String segment) {
    final colon = segment.indexOf(':');
    final name = colon == -1 ? segment : segment.substring(0, colon);
    final args = colon == -1
        ? const <String>[]
        : _arguments(segment.substring(colon + 1));
    num number(int i) => num.parse(args[i]);
    int integer(int i) => int.parse(args[i]);
    // Laravel's validateBoolean: only a first parameter that is exactly `strict`.
    // So validateInteger and validateNumeric, and `ascii` in validateAlpha.
    final strict = args.isNotEmpty && args[0] == 'strict';
    final ascii = args.isNotEmpty && args[0] == 'ascii';
    return switch (name) {
      'required' => Rules.required(),
      'nullable' => Rules.nullable(),
      'sometimes' => Rules.sometimes(),
      'bail' => Rules.bail(),
      'present' => Rules.present(),
      'filled' => Rules.filled(),
      'prohibited' => Rules.prohibited(),
      'required_if' => Rules.requiredIfIn(args[0], args.sublist(1)),
      'required_unless' => Rules.requiredUnlessIn(args[0], args.sublist(1)),
      'accepted' => Rules.accepted(),
      'accepted_if' => Rules.acceptedIf(args[0], args.sublist(1)),
      'declined' => Rules.declined(),
      'declined_if' => Rules.declinedIf(args[0], args.sublist(1)),
      'required_with' => Rules.requiredWith(args),
      'required_with_all' => Rules.requiredWithAll(args),
      'required_without_all' => Rules.requiredWithoutAll(args),
      'required_if_accepted' => Rules.requiredIfAccepted(args[0]),
      'present_if' => Rules.presentIf(args[0], args.sublist(1)),
      'prohibited_if' => Rules.prohibitedIf(args[0], args.sublist(1)),
      'prohibited_unless' => Rules.prohibitedUnless(args[0], args.sublist(1)),
      'prohibits' => Rules.prohibits(args),
      'missing' => Rules.missing(),
      'missing_if' => Rules.missingIf(args[0], args.sublist(1)),
      'missing_unless' => Rules.missingUnless(args[0], args.sublist(1)),
      'missing_with' => Rules.missingWith(args),
      'missing_with_all' => Rules.missingWithAll(args),
      'present_unless' => Rules.presentUnless(args[0], args.sublist(1)),
      'present_with' => Rules.presentWith(args),
      'present_with_all' => Rules.presentWithAll(args),
      'prohibited_if_accepted' => Rules.prohibitedIfAccepted(args[0]),
      'prohibited_if_declined' => Rules.prohibitedIfDeclined(args[0]),
      'required_if_declined' => Rules.requiredIfDeclined(args[0]),
      'required_array_keys' => Rules.requiredArrayKeys(args),
      'contains' => Rules.contains(args),
      'doesnt_contain' => Rules.doesntContain(args),
      'doesnt_start_with' => Rules.doesntStartWith(args),
      'doesnt_end_with' => Rules.doesntEndWith(args),
      'in_array' => Rules.inArray(args[0]),
      'in_array_keys' => Rules.inArrayKeys(args),
      'array_keys' => Rules.arrayKeys(args),
      'hex_color' => Rules.hexColor(),
      'mac_address' => Rules.macAddress(),
      'encoding' => Rules.encoding(args[0]),
      'base64' => Rules.base64(),
      'exclude' => Rules.exclude(),
      'exclude_if' => Rules.excludeIf(args[0], args.sublist(1)),
      'exclude_unless' => Rules.excludeUnless(args[0], args.sublist(1)),
      'exclude_with' => Rules.excludeWith(args[0]),
      'exclude_without' => Rules.excludeWithoutAny(args),
      'gt' => Rules.gt(args[0]),
      'gte' => Rules.gte(args[0]),
      'lt' => Rules.lt(args[0]),
      'lte' => Rules.lte(args[0]),
      'decimal' => Rules.decimal(
        integer(0),
        args.length > 1 ? integer(1) : null,
      ),
      'multiple_of' => Rules.multipleOf(args[0]),
      'min_digits' => Rules.minDigits(integer(0)),
      'max_digits' => Rules.maxDigits(integer(0)),
      'max_bytes' => Rules.maxBytes(integer(0)),
      'date_equals' => Rules.dateEquals(args[0]),
      'timezone' => Rules.timezone(_timezoneGroup(args)),
      'required_without' => Rules.requiredWithout(args),
      'string' => Rules.string(),
      'integer' || 'int' => Rules.integer(strict: strict),
      'numeric' => Rules.numeric(strict: strict),
      'boolean' || 'bool' => Rules.boolean(strict: strict),
      'array' => Rules.array(args.isEmpty ? null : args),
      'list' => Rules.list(),
      'map' || 'object' => Rules.map(),
      'email' => EmailRule.checked({...args}),
      'active_url' => Rules.activeUrl(),
      'current_password' => Rules.currentPassword(
        guard: args.isEmpty ? null : args.first,
      ),
      'url' => Rules.url(protocols: args),
      'file' => Rules.file(),
      'image' => Rules.image(allowSvg: args.contains('allow_svg')),
      'dimensions' => DimensionsRule({
        for (final arg in args)
          arg.split('=').first: arg.contains('=')
              ? arg.substring(arg.indexOf('=') + 1)
              : null,
      }),
      'mimes' => Rules.mimes([for (final a in args) a.toLowerCase()]),
      'mimetypes' => Rules.mimetypes(args),
      'extensions' => Rules.extensions([for (final a in args) a.toLowerCase()]),
      // Laravel's validateUuid: a version only when it is the one parameter.
      'uuid' => Rules.uuid(version: args.length == 1 ? args[0] : null),
      'ulid' => Rules.ulid(),
      'ip' => Rules.ip(),
      'ipv4' => Rules.ipv4(),
      'ipv6' => Rules.ipv6(),
      'json' => Rules.json(),
      'alpha' => Rules.alpha(ascii: ascii),
      'alpha_num' => Rules.alphaNum(ascii: ascii),
      'alpha_dash' => Rules.alphaDash(ascii: ascii),
      'ascii' => Rules.ascii(),
      'lowercase' => Rules.lowercase(),
      'uppercase' => Rules.uppercase(),
      'regex' => Rules.regex(_regexFrom(segment)),
      'not_regex' => Rules.notRegex(_regexFrom(segment)),
      'min' => Rules.min(number(0)),
      'max' => Rules.max(number(0)),
      'between' => Rules.between(number(0), number(1)),
      'size' => Rules.size(number(0)),
      'digits' => Rules.digits(integer(0)),
      'digits_between' => Rules.digitsBetween(integer(0), integer(1)),
      'in' => Rules.inList(args),
      'not_in' => Rules.notIn(args),
      'distinct' => Rules.distinct(
        strict: args.contains('strict'),
        ignoreCase: args.contains('ignore_case'),
      ),
      'confirmed' => Rules.confirmed(args.isEmpty ? null : args[0]),
      'same' => Rules.same(args[0]),
      'different' => Rules.differentFrom(args),
      'starts_with' => Rules.startsWith(args),
      'ends_with' => Rules.endsWith(args),
      'date' => Rules.date(),
      'date_format' => Rules.dateFormat(args),
      'after' => Rules.after(args[0]),
      'after_or_equal' => Rules.afterOrEqual(args[0]),
      'before' => Rules.before(args[0]),
      'before_or_equal' => Rules.beforeOrEqual(args[0]),
      // The arguments after these are `column,value` where conditions
      // (13.x ValidatesAttributes::getUniqueExtra 1172-1179,
      // getExistCount 1071-1082, getExtraConditions 1243-1254).
      'unique' => _withConditions(
        _unique(args),
        args.length > 4 ? args.sublist(4) : const [],
        segment,
      ),
      'exists' => _withConditions(
        Rules.exists(args[0], _column(args)),
        args.length > 2 ? args.sublist(2) : const [],
        segment,
      ),
      'password' => Rules.password(min: args.isEmpty ? 8 : integer(0)),
      _ => throw ArgumentError.value(
        segment,
        'rule',
        'Unknown validation rule "$name"${_suggestion(name)}',
      ),
    };
  }

  static String _suggestion(String name) => switch (RuleNames.nearest(name)) {
    null => '',
    final meant => ' (did you mean "$meant"?)',
  };

  /// The column of `unique` and `exists`: the name of the field where it is
  /// left out or `NULL` (13.x getQueryColumn).
  static String? _column(List<String> args) =>
      args.length > 1 && args[1] != 'NULL' ? args[1] : null;

  /// `unique:table,column,ignore,idColumn`. The ignore is Laravel's
  /// (13.x getUniqueIds 1136-1141, prepareUniqueId 1149-1164): `[field]`
  /// reads the key from that input field when the rule runs; otherwise
  /// [UniqueRule.skippedKey] (`null` in any case skips nothing).
  static UniqueRule _unique(List<String> args) {
    final column = _column(args);
    final idColumn = args.length > 3 ? args[3] : 'id';
    if (args.length < 3) {
      return Rules.unique(args[0], column, null, idColumn);
    }
    final field = RegExp(r'\[(.*)\]').firstMatch(args[2])?[1];
    return field != null
        ? UniqueRule(
            args[0],
            column: column,
            idColumn: idColumn,
            ignoreFrom: field,
          )
        : Rules.unique(
            args[0],
            column,
            UniqueRule.skippedKey(args[2]),
            idColumn,
          );
  }

  /// [rule] with the `column,value` pairs of [extra] as where conditions,
  /// as Laravel builds them:
  ///
  /// - `getExtraConditions` (1243-1254) makes a PHP array of the pairs, so
  ///   a column given twice keeps its first place and its last value (as a
  ///   Dart map does);
  /// - `DatabasePresenceVerifier::addWhere` (13.x, 102-115) reads `NULL`
  ///   as `whereNull`, `NOT_NULL` as `whereNotNull`, a `!` prefix as
  ///   `!=`, and any other value as `=`.
  ///
  /// An odd number of arguments has no value for its last column (Laravel
  /// reads past the array, an error), so it is refused.
  static Rule _withConditions(Rule rule, List<String> extra, String segment) {
    if (extra.length.isOdd) {
      throw ArgumentError.value(
        segment,
        'rule',
        'The where conditions of unique/exists come in column,value pairs; '
            '"${extra.last}" has no value',
      );
    }
    final conditions = <String, String>{
      for (var i = 0; i < extra.length; i += 2) extra[i]: extra[i + 1],
    };
    var result = rule;
    for (final MapEntry(key: column, value: value) in conditions.entries) {
      QueryBuilder condition(QueryBuilder query) => switch (value) {
        'NULL' => query.whereNull(column),
        'NOT_NULL' => query.whereNotNull(column),
        _ when value.startsWith('!') => query.where(
          column,
          '!=',
          value.substring(1),
        ),
        _ => query.where(column, value),
      };
      result = switch (result) {
        final UniqueRule unique => unique.where(condition),
        final ExistsRule exists => exists.where(condition),
        _ => result,
      };
    }
    return result;
  }

  /// `timezone:Asia`; `per_country` needs data this database does not have.
  static String _timezoneGroup(List<String> args) {
    if (args.length > 1) {
      throw ArgumentError.value(
        args.join(','),
        'rule',
        'timezone takes a group, not a country',
      );
    }
    return args.isEmpty ? 'all' : args[0];
  }

  /// `regex:/^[a-z]+$/i` → [RegExp] (delimiters stripped; the `i`, `m`,
  /// `s` and `u` flags map to the matching [RegExp] options because Dart has
  /// no inline `(?i)` syntax).
  static RegExp _regexFrom(String segment) {
    var body = segment.substring(segment.indexOf(':') + 1);
    var flags = '';
    if (body.length >= 2 && body.startsWith('/')) {
      final end = body.lastIndexOf('/');
      flags = body.substring(end + 1);
      body = body.substring(1, end);
    }
    return RegExp(
      body,
      caseSensitive: !flags.contains('i'),
      multiLine: flags.contains('m'),
      dotAll: flags.contains('s'),
      unicode: flags.contains('u'),
    );
  }
}
