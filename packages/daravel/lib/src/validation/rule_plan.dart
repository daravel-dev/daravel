import 'input_path.dart';
import 'rule.dart';
import 'rule_parser.dart';
import 'rules.dart' show ArrayRule, DecimalRule, IntegerRule, NumericRule;
import 'validated_data.dart';

/// A map of rules that is nothing but known texts under plain keys
/// (`{'text': 'required|string|max:255'}`), read once and kept for the next
/// request with the same one: every request brings the same few maps, and the
/// `Validator` made lists, maps and paths of them each time.
///
/// Not exported. A plan only says what passes. For anything else (a value
/// that fails, a rule that waits or looks outside the input, a key with a dot
/// or an asterisk) the caller asks the `Validator`, which alone knows the
/// errors and their words. That a value is then looked at twice cannot be
/// seen: the rules of a plan do nothing but look at the input.
final class RulePlan {
  RulePlan._(this._attributes, this._next);

  final List<_Attribute> _attributes;

  /// Another plan of the same [_place].
  final RulePlan? _next;

  /// The plan of [rules]; null when it has none, or none yet: the texts are
  /// known only once a `Validator` has read them.
  static RulePlan? of(Map<String, Object> rules) {
    RulePlan? plan;
    var place = 0;
    var i = 0;
    for (final MapEntry(:key, :value) in rules.entries) {
      if (value is! String) {
        return null;
      }
      if (i == 0) {
        place = _place(key, value, rules.length);
        plan = _plans[place];
      }
      if (plan == null || !plan._has(i, key, value, rules.length)) {
        return _another(rules, place);
      }
      i++;
    }
    return plan;
  }

  /// The plans by [_place], as many as it can be, each place with up to
  /// [_mostNext] of them: a text can have a value of the request in it
  /// (`max:7`), so there is no end to the maps there may be.
  static final List<RulePlan?> _plans = List.filled(256, null);
  static const int _mostNext = 4;

  /// The most keys of a map with a plan, and the longest of them. The parser
  /// bounds the texts it keeps.
  static const int _mostKeys = 64;
  static const int _longestKey = 128;

  static int _place(String key, String text, int length) {
    final hash = key.hashCode ^ text.hashCode * 31 ^ length;
    return (hash ^ hash >> 8 ^ hash >> 16) & 0xFF;
  }

  /// Whether the entry [i] of a map of [length] is this plan's.
  bool _has(int i, String key, String text, int length) {
    final attributes = _attributes;
    if (attributes.length != length || i >= length) {
      return false;
    }
    final attribute = attributes[i];
    return attribute.text == text && attribute.key == key;
  }

  bool _isOf(Map<String, Object> rules) {
    var i = 0;
    for (final MapEntry(:key, :value) in rules.entries) {
      if (value is! String || !_has(i++, key, value, rules.length)) {
        return false;
      }
    }
    return true;
  }

  static RulePlan? _another(Map<String, Object> rules, int place) {
    var count = 0;
    for (var plan = _plans[place]; plan != null; plan = plan._next) {
      if (plan._isOf(rules)) {
        return plan;
      }
      count++;
    }
    if (rules.length > _mostKeys) {
      return null;
    }
    final attributes = <_Attribute>[];
    for (final MapEntry(:key, :value) in rules.entries) {
      final list = value is String ? RuleParser.keptForPlan(value) : null;
      if (list == null ||
          key.length > _longestKey ||
          key.contains('.') ||
          key.contains('*')) {
        return null;
      }
      attributes.add(_Attribute(key, value as String, list));
    }
    return _plans[place] = RulePlan._(
      attributes,
      count < _mostNext ? _plans[place] : null,
    );
  }

  /// What the rules name of [input], when every one of them passes; else
  /// null. [input] is only read.
  ValidatedData? validated(Map<String, Object?> input) {
    final result = <String, Object?>{};
    final attributes = _attributes;
    for (var i = 0; i < attributes.length; i++) {
      final attribute = attributes[i];
      final key = attribute.key;
      final value = input[key];
      final present = value != null || input.containsKey(key);
      if (!attribute._passes(value, input, present: present)) {
        return null;
      }
      if (present) {
        result[key] = value;
      }
    }
    return ValidatedData(result);
  }
}

/// A key of a [RulePlan] and its rules, as `Validator` runs them.
final class _Attribute {
  _Attribute(this.key, this.text, List<Rule> rules)
    : _pattern = PathPattern.ofRule(key),
      _isNullable = rules.any((rule) => rule is NullableRule),
      _isSometimes = rules.any((rule) => rule is SometimesRule),
      _isNumeric = rules.any(
        (rule) =>
            rule is NumericRule || rule is IntegerRule || rule is DecimalRule,
      ),
      _isArray = rules.any((rule) => rule is ArrayRule),
      _always = _those(rules, implicit: true),
      _filled = _those(rules, implicit: false);

  final String key;

  /// The rules as they were written.
  final String text;

  final PathPattern _pattern;
  final bool _isNullable;
  final bool _isSometimes;
  final bool _isNumeric;
  final bool _isArray;

  /// The rules that run also without a value, and those that need one. Where
  /// all have to pass, their order says nothing.
  final List<Rule> _always;
  final List<Rule> _filled;

  static List<Rule> _those(List<Rule> rules, {required bool implicit}) =>
      List.unmodifiable([
        for (final rule in rules)
          if (rule is! NullableRule &&
              rule is! SometimesRule &&
              rule is! BailRule &&
              rule.implicit == implicit)
            rule,
      ]);

  bool _passes(
    Object? value,
    Map<String, Object?> input, {
    required bool present,
  }) {
    if (!present && _isSometimes) {
      return true;
    }
    final context = ValidationContext.at(
      path: _pattern.own,
      rulePattern: _pattern,
      value: value,
      present: present,
      data: input,
      numeric: _isNumeric,
      isArray: _isArray,
    );
    final always = _always;
    for (var i = 0; i < always.length; i++) {
      if (always[i].passes(context) != null) {
        return false;
      }
    }
    if (!present ||
        value == null && _isNullable ||
        value is String && isBlank(value)) {
      return true;
    }
    final filled = _filled;
    for (var i = 0; i < filled.length; i++) {
      if (filled[i].passes(context) != null) {
        return false;
      }
    }
    return true;
  }
}
