// FROZEN COPY, for test/validation/input_path_differential_test.dart only.
// Source: packages/daravel/lib/src/validation/rule.dart
// at commit e3af1333d5e8384ab065ca3a432819376cb14c89.
// Changed from the source: this header and the import lines (a file that
// is not frozen is imported from package:daravel); any other change is
// marked with a comment starting `FROZEN:`. Do not edit: it is what the
// validator is compared with.

import 'dart:async';

import 'package:meta/meta.dart';

import 'package:daravel/src/foundation/container.dart';
import 'package:daravel/src/foundation/locale.dart';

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

/// Everything a [Rule] needs to evaluate one attribute (BLUEPRINT_V2 §7.4.1).
final class ValidationContext {
  /// The context of [attribute] (the concrete path, such as `items.2.id`),
  /// matched by the rule key [pattern], whose [value] was [present] in
  /// [data].
  const ValidationContext({
    required this.attribute,
    required this.pattern,
    required this.value,
    required this.present,
    required this.data,
    this.container,
    this.locale = 'en',
    this.numeric = false,
    this.isArray = false,
    this.booleans = const <String>{},
    this.attributeNames = const <String, String>{},
    this.memo,
  });

  /// The attributes with a `boolean` rule (Laravel's
  /// `shouldConvertToBoolean`).
  final Set<String> booleans;

  /// The custom attribute names of this validation.
  final Map<String, String> attributeNames;

  /// [attribute] as a message shows it, with its `*` replaced as [resolve]
  /// does: the custom name given for the resolved path or, without an entry
  /// for it, for the path as written; then the application's translation
  /// line `validation.attributes.<path>` for the same two paths, in
  /// [locale] and the translator's fallback locale; else the resolved path
  /// with `_` as spaces. A name that is empty or `'0'` is none.
  String displayName(String attribute) =>
      _displayName(resolve(attribute), attribute);

  /// This context's own [attribute] as its messages show it: as
  /// [displayName], the path as written being the rule key [pattern].
  @internal
  String get ownDisplayName => _displayName(attribute, pattern);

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
  String resolve(String path) {
    if (!path.contains('*') || !pattern.contains('*')) {
      return path;
    }
    final keys = <String>[];
    final patternParts = pattern.split('.');
    final attributeParts = attribute.split('.');
    for (var i = 0; i < patternParts.length && i < attributeParts.length; i++) {
      if (patternParts[i] == '*') {
        keys.add(attributeParts[i]);
      }
    }
    var next = 0;
    return path.replaceAllMapped(
      '*',
      (m) => next < keys.length ? keys[next++] : '*',
    );
  }

  /// Whether the attribute also carries a `numeric` or `integer` rule, so
  /// size rules (`min`, `max`, `between`, `size`) measure a string by its
  /// numeric value, as Laravel does.
  final bool numeric;

  /// FROZEN: whether the attribute also carries an `array` rule (1.34).
  final bool isArray;

  /// Concrete attribute path (`items.2.id`).
  final String attribute;

  /// Rule key as written (`items.*.id`).
  final String pattern;

  /// Current value (`null` when absent).
  final Object? value;

  /// Whether the attribute key exists in the input.
  final bool present;

  /// The complete input.
  final Map<String, Object?> data;

  /// Container for rules that need services (`unique`, `exists`).
  final Container? container;

  /// Values a rule computes once per validation run and reuses for every
  /// attribute (`distinct` counts a list once, not once per item). A fresh
  /// map for each `Validator.run`; null for a context built elsewhere, where
  /// a rule computes as before. Keys hold [data] itself, so the input an
  /// excluded attribute leaves behind (a new map) gets entries of its own.
  final Map<Object, Object?>? memo;

  /// Locale used for messages.
  final String locale;

  /// Looks up another attribute by dot path from the root; a `*` in [path]
  /// is [resolve]d first.
  Object? root(String path) => dig(data, resolve(path));

  /// Whether another attribute's key exists, by dot path from the root
  /// (Laravel's `Arr::has`); a `*` in [path] is [resolve]d first.
  bool has(String path) => exists(data, resolve(path));

  /// Looks up a sibling of the current attribute (`items.2.qty` from
  /// `items.2.id` when [key] is `qty`).
  Object? sibling(String key) {
    final dot = attribute.lastIndexOf('.');
    return dig(data, dot == -1 ? key : '${attribute.substring(0, dot)}.$key');
  }

  /// [segment] as an index of a list of [length]: only the canonical form
  /// of an index that exists (`'1'`, not `'01'`, `'+1'`, `'-1'` or
  /// `' 1'`), else null. PHP reads `'01'` as a string key, never as the
  /// index 1 (`Arr::get`/`Arr::exists` use `array_key_exists`,
  /// `laravel/framework` 12.x `src/Illuminate/Collections/Arr.php`
  /// :263-279, :480-510). Every place the validator reads a path segment
  /// as an index uses this.
  @internal
  static int? listIndex(String segment, int length) {
    final index = int.tryParse(segment);
    return index != null && index >= 0 && index < length && '$index' == segment
        ? index
        : null;
  }

  /// Dot-path lookup supporting list indexes.
  static Object? dig(Object? source, String path) {
    Object? current = source;
    for (final segment in path.split('.')) {
      if (current is Map<Object?, Object?>) {
        if (!current.containsKey(segment)) {
          return null;
        }
        current = current[segment];
      } else if (current is List<Object?>) {
        final index = listIndex(segment, current.length);
        if (index == null) {
          return null;
        }
        current = current[index];
      } else {
        return null;
      }
    }
    return current;
  }

  /// Whether [path] exists in [source] (a `null` value still counts).
  static bool exists(Object? source, String path) {
    Object? current = source;
    for (final segment in path.split('.')) {
      if (current is Map<Object?, Object?>) {
        if (!current.containsKey(segment)) {
          return false;
        }
        current = current[segment];
      } else if (current is List<Object?>) {
        final index = listIndex(segment, current.length);
        if (index == null) {
          return false;
        }
        current = current[index];
      } else {
        return false;
      }
    }
    return true;
  }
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

/// Whether [value] counts as empty for `required` (Laravel semantics).
bool isEmptyValue(Object? value) => switch (value) {
  null => true,
  String() => value.trim().isEmpty,
  List<Object?>() => value.isEmpty,
  Map<Object?, Object?>() => value.isEmpty,
  _ => false,
};
