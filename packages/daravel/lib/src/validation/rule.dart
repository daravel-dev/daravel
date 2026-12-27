import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';

import '../foundation/container.dart';
import '../foundation/locale.dart';
import '../foundation/secret_hash.dart';
import 'input_path.dart';

/// The `validation.attributes` translation lines one validation run asked
/// for: the application's lines are resolved once, and each key is looked
/// up once in the run's locale, however many rules fail on its attribute.
/// Outside an application, or in one without a translator, there are none.
final class _AttributeLines {
  _AttributeLines(this._locale)
    : _lines = Container.currentOrNull?.tryMake<TranslationLines>();

  final String _locale;
  final TranslationLines? _lines;
  final Map<String, String?> _found = {};

  /// The line `validation.attributes.<key>` as it is written, in the
  /// locale, else in the translator's fallback locale; null without one.
  String? operator [](String key) {
    final lines = _lines;
    if (lines == null) {
      return null;
    }
    final found = _found[key];
    if (found != null || _found.containsKey(key)) {
      return found;
    }
    return _found[key] = lines.line(
      'validation.attributes.$key',
      locale: _locale,
    );
  }
}

/// [name] when it names something. Laravel takes a custom attribute or a
/// line only when PHP reads it as true (`getDisplayableAttribute`), so the
/// empty string and `'0'` are no name.
String? _displayable(String? name) =>
    name == null || name.isEmpty || name == '0' ? null : name;

/// The attributes with a `boolean` rule of one validation. The client writes
/// the keys of the input, so a name may be long, and there may be one for each
/// element: the [names] are written only when a rule asks for them.
@internal
final class BooleanFields {
  /// Those at [paths].
  BooleanFields(this.paths);

  /// Where they are.
  final Set<InputPath> paths;

  /// Their dotted names.
  late final Set<String> names = LinkedHashSet(hashCode: secretHash)
    ..addAll([for (final path in paths) path.dotted]);
}

/// Everything a [Rule] needs to evaluate one attribute (BLUEPRINT_V2 §7.4.1).
final class ValidationContext {
  /// The context of [attribute] (the concrete path, such as `items.2.id`),
  /// matched by the rule key [pattern], whose [value] was [present] in
  /// [data].
  const ValidationContext({
    required String this._attribute,
    required this.pattern,
    required this.value,
    required this.present,
    required this.data,
    this.container,
    this.locale = 'en',
    this.numeric = false,
    Set<String> this._booleans = const <String>{},
    this.attributeNames = const <String, String>{},
    this.memo,
  }) : _path = null,
       _rulePattern = null,
       booleanFields = null,
       _maps = null,
       isArray = false,
       _dateFormats = const <InputPath, String>{};

  /// The context of the attribute at [path], matched by the rule key
  /// [rulePattern]: as the unnamed constructor, with [attribute] and
  /// [pattern] rendered from the two, which the context keeps and reads
  /// instead of them.
  @internal
  ValidationContext.at({
    required InputPath this._path,
    required PathPattern rulePattern,
    required this.value,
    required this.present,
    required this.data,
    this._maps,
    this.container,
    this.locale = 'en',
    this.numeric = false,
    this.booleanFields,
    this.attributeNames = const <String, String>{},
    this.memo,
    this.isArray = false,
    this._dateFormats = const <InputPath, String>{},
  }) : _attribute = null,
       _booleans = null,
       pattern = rulePattern.written,
       _rulePattern = rulePattern;

  final InputPath? _path;
  final PathPattern? _rulePattern;

  /// Where [attribute] is in the input. A context built from the dotted
  /// [attribute] alone reads it back from that.
  @internal
  InputPath get inputPath => _path ?? InputPath.legacyReparse(attribute);

  /// The rule key [pattern], parsed.
  @internal
  PathPattern get rulePattern => _rulePattern ?? PathPattern.parse(pattern);

  /// The attributes with a `boolean` rule (Laravel's
  /// `shouldConvertToBoolean`).
  Set<String> get booleans =>
      _booleans ?? booleanFields?.names ?? const <String>{};

  final Set<String>? _booleans;

  /// [booleans] in a context the validator made; null when there are none.
  @internal
  final BooleanFields? booleanFields;

  /// Whether the field [other], as a rule names it, has a `boolean` rule.
  @internal
  bool isBoolean(String other) {
    final names = _booleans;
    if (names != null) {
      return names.isNotEmpty &&
          (names.contains(resolve(other)) || names.contains(other));
    }
    final paths = booleanFields?.paths;
    if (paths == null) {
      return false;
    }
    final written = PathPattern.parse(other);
    return paths.contains(_resolved(written)) || paths.contains(written.own);
  }

  /// The custom attribute names of this validation.
  final Map<String, String> attributeNames;

  /// [attribute] as a message shows it, with its `*` replaced as [resolve]
  /// does: the custom name given for the resolved path or, without an entry
  /// for it, for the path as written; then the application's translation
  /// line `validation.attributes.<path>` for the same two paths, in
  /// [locale] and the translator's fallback locale; else the resolved path
  /// with `_` as spaces. A name that is empty or `'0'` is none.
  ///
  /// The entries of the path as written do not name a resolved path in
  /// which a `*` is a key that holds a dot: Laravel matches each `*` of such
  /// an entry as `[^.]*` against the resolved path, whose dots it has written
  /// back (`getAttributeFromLocalArray`). A dot that is escaped in the path
  /// (`a\.b`) is written alone in an entry.
  String displayName(String attribute) {
    final written = PathPattern.parse(attribute);
    final resolved = _resolved(written);
    return _displayName(
      resolved.dotted,
      written.takesDot(resolved) ? resolved.dotted : written.dotted,
    );
  }

  /// This context's own [attribute] as its messages show it: as
  /// [displayName], the path as written being the rule key [pattern].
  @internal
  String get ownDisplayName =>
      _displayName(attribute, matchesRuleKey ? rulePattern.dotted : attribute);

  /// Whether the custom names and messages of the rule key [pattern] are
  /// this attribute's: not when a `*` of it is a key that holds a dot, which
  /// Laravel's `[^.]*` for a `*` does not match once the dot is written
  /// back (`FormatsMessages::getFromLocalArray` and
  /// `getAttributeFromLocalArray`, 12.x :100-146, :352-369).
  @internal
  bool get matchesRuleKey => !rulePattern.takesDot(inputPath);

  /// [path] as a message shows it when a rule does not [resolve] its `*`
  /// (`in_array`, `date_equals`): as [displayName], for the path as written
  /// only.
  @internal
  String writtenDisplayName(String path) => _displayName(path, path);

  // Laravel's getDisplayableAttribute (13.x FormatsMessages.php 275-309)
  // goes through two names, the attribute and then the rule key it came
  // from. For each it asks the custom attributes and then the translation
  // lines (getAttributeFromLocalArray, 333-351), and each answers with its
  // entry under that name or, without one, with its entry under a key with
  // `*` that matches the name: here, the rule key. An answer counts only
  // when PHP reads it as true. So an empty entry for the attribute ends the
  // lookup among the custom attributes, not the whole one: the lines of the
  // attribute come next, and the custom name of the rule key after them.
  String _displayName(String concrete, String written) {
    final names = attributeNames;
    final ruleKey = written == concrete ? null : written;
    final custom = _displayable(
      names[concrete] ?? (ruleKey == null ? null : names[ruleKey]),
    );
    if (custom != null) {
      return custom;
    }
    final lines = _attributeLines();
    final line = _displayable(
      lines[concrete] ?? (ruleKey == null ? null : lines[ruleKey]),
    );
    if (line != null) {
      return line;
    }
    if (ruleKey != null) {
      final ofRuleKey =
          _displayable(names[ruleKey]) ?? _displayable(lines[ruleKey]);
      if (ofRuleKey != null) {
        return ofRuleKey;
      }
    }
    return concrete.replaceAll('_', ' ');
  }

  // One for each run: [memo] is the run's, and so is [locale].
  _AttributeLines _attributeLines() {
    final memo = this.memo;
    return memo == null
        ? _AttributeLines(locale)
        : (memo[_AttributeLines] ??= _AttributeLines(locale))
              as _AttributeLines;
  }

  /// [path] with each `*` replaced by the key the current [attribute] has
  /// at the matching `*` of its [pattern], in order: `items.*.b` is
  /// `items.2.b` while validating `items.2.a` of `items.*.a` (Laravel's
  /// `getExplicitKeys` and `replaceAsterisksInParameters`, which the
  /// dependent rules' other fields go through). Without a `*`, or when the
  /// pattern has none, [path] is returned as is.
  String resolve(String path) => _resolved(PathPattern.parse(path)).dotted;

  // [written] as this attribute sees it, a place in the input.
  InputPath _resolved(PathPattern written) =>
      written.resolveAgainst(inputPath, matchedBy: rulePattern);

  /// Whether the attribute also carries a `numeric` or `integer` rule, so
  /// size rules (`min`, `max`, `between`, `size`) measure a string by its
  /// numeric value, as Laravel does.
  final bool numeric;

  /// Whether the attribute also carries an `array` rule, with which `in` is
  /// about each element.
  @internal
  final bool isArray;

  // The first format of each attribute with a `date_format` rule, by which
  // `after`, `before` and `date_equals` read a date (Laravel's
  // `getDateFormat`).
  final Map<InputPath, String> _dateFormats;

  /// The first format of this attribute's `date_format` rule.
  @internal
  String? get dateFormat =>
      _dateFormats.isEmpty ? null : _dateFormats[inputPath];

  /// The first format of the `date_format` rule of the field [other], as a
  /// rule names it.
  @internal
  String? dateFormatOf(String other) => _dateFormats.isEmpty
      ? null
      : _dateFormats[_resolved(PathPattern.parse(other))];

  /// Concrete attribute path (`items.2.id`).
  String get attribute => _attribute ?? _path!.dotted;

  // Null when the context has a [_path], which renders it once it is asked
  // for: most items of a list pass without anybody asking.
  final String? _attribute;

  /// Rule key as written (`items.*.id`).
  final String pattern;

  /// Current value (`null` when absent).
  final Object? value;

  /// Whether the attribute key exists in the input.
  final bool present;

  /// The complete input.
  final Map<String, Object?> data;

  /// Those of the run, to follow a path through [data] with.
  final InputMaps? _maps;

  /// Container for rules that need services (`unique`, `exists`).
  final Container? container;

  /// Values a rule computes once per validation run and reuses for every
  /// attribute (`distinct` counts a list once, not once per item). A fresh
  /// map for each `Validator.run`; null for a context built elsewhere, where
  /// a rule computes as before. Keys hold [data] itself, so the input an
  /// excluded attribute leaves behind (a new map) gets entries of its own:
  /// each excluded attribute makes another [data], and what a rule keeps
  /// under it is computed again after each.
  final Map<Object, Object?>? memo;

  /// Locale used for messages.
  final String locale;

  /// Looks up another attribute by dot path from the root; a `*` in [path]
  /// is [resolve]d first, and `a\.b` is the key `a.b`.
  Object? root(String path) =>
      _resolved(PathPattern.parse(path)).lookup(data, _maps).value;

  /// Whether another attribute's key exists, by dot path from the root
  /// (Laravel's `Arr::has`); a `*` in [path] is [resolve]d first.
  bool has(String path) =>
      _resolved(PathPattern.parse(path)).lookup(data, _maps).found;

  /// Looks up a sibling of the current attribute (`items.2.qty` from
  /// `items.2.id` when [key] is `qty`).
  Object? sibling(String key) =>
      inputPath.parent.descend(InputPath.parse(key)).lookup(data, _maps).value;

  /// What is at `<attribute>_confirmation`: the key of this attribute with
  /// `_confirmation` added, in the map or list that holds it. A key with a
  /// dot or an asterisk in it is that key, as in Laravel, where it holds
  /// placeholders (`validateConfirmed`).
  @internal
  Object? get confirmation {
    final path = inputPath;
    final key = path.segments.last.key;
    return path.parent
        .child(PathSegment('${key}_confirmation'))
        .lookup(data, _maps)
        .value;
  }

  /// [segment] as an index of a list of [length]: only the canonical form
  /// of an index that exists (`'1'`, not `'01'`, `'+1'`, `'-1'` or
  /// `' 1'`), else null ([PathSegment.canonicalIndex], which every place
  /// that reads a path segment as an index goes through).
  @internal
  static int? listIndex(String segment, int length) =>
      PathSegment(segment).indexIn(length);

  /// Dot-path lookup supporting list indexes.
  static Object? dig(Object? source, String path) =>
      InputPath.parse(path).lookup(source).value;

  /// Whether [path] exists in [source] (a `null` value still counts).
  static bool exists(Object? source, String path) =>
      InputPath.parse(path).lookup(source).found;
}

/// A validation rule. [passes] returns `null` on success or a message
/// reference on failure: either a translation key such as `min.string`
/// (resolved with [parameters]) or a literal message containing a space.
abstract class Rule {
  /// Rules are usually const.
  const Rule();

  /// Rule identifier used in messages and the string DSL (`required`).
  String get name;

  /// Implicit rules run even when the attribute is absent or empty
  /// (`required*`, `present`, `prohibited*`).
  bool get implicit => false;

  /// Placeholder values for messages (`:min`, `:other`, `:values`).
  Map<String, Object?> get parameters => const <String, Object?>{};

  /// [parameters] for a failure on [context], for a placeholder that shows
  /// the input (`accepted_if`'s `:value`).
  Map<String, Object?> parametersFor(ValidationContext context) => parameters;

  /// Hint for OpenAPI generation (`{'type': 'string', 'maxLength': 32}`).
  Map<String, Object?> get schemaHint => const <String, Object?>{};

  /// Checks the value in [context]: the message key or text when it fails,
  /// null when it passes.
  FutureOr<String?> passes(ValidationContext context);
}

/// Marker: `null` values skip the remaining rules.
final class NullableRule extends Rule {
  /// The nullable marker; use [Rules.nullable].
  const NullableRule();
  @override
  String get name => 'nullable';
  @override
  String? passes(ValidationContext context) => null;
}

/// Marker: validate only when the attribute is present.
final class SometimesRule extends Rule {
  /// The sometimes marker; use [Rules.sometimes].
  const SometimesRule();
  @override
  String get name => 'sometimes';
  @override
  String? passes(ValidationContext context) => null;
}

/// Marker: stop validating the attribute after the first failure.
final class BailRule extends Rule {
  /// The bail marker; use [Rules.bail].
  const BailRule();
  @override
  String get name => 'bail';
  @override
  String? passes(ValidationContext context) => null;
}

/// Whether [value] counts as empty for `required`. The spaces of Unicode do
/// too, which Laravel's `required` takes: nobody sees an answer in them.
bool isEmptyValue(Object? value) {
  if (value is! String) {
    return holdsNothing(value);
  }
  if (value.isEmpty) {
    return true;
  }
  // Nearly every text is told by its first character.
  final first = value.codeUnitAt(0);
  return (first <= 0x20 || first >= 0x7F) && value.trim().isEmpty;
}

/// Whether [value] is nothing that a `prohibited` field may not hold.
@internal
bool holdsNothing(Object? value) => switch (value) {
  null => true,
  String() => isBlank(value),
  List<Object?>() => value.isEmpty,
  Map<Object?, Object?>() => value.isEmpty,
  _ => false,
};

/// Whether [text] is nothing but the white space that PHP's `trim` takes
/// off, so that only the implicit rules run on it. A no-break space and the
/// other spaces of Unicode are text, as in Laravel. (So is a NUL here.)
@internal
bool isBlank(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit != 0x20 && (unit < 0x09 || unit > 0x0D || unit == 0x0C)) {
      return false;
    }
  }
  return true;
}
