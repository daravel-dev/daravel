import 'package:meta/meta.dart';

import '../foundation/container.dart';
import 'input_path.dart';
import 'rule.dart';
import 'rule_parser.dart';
import 'rules.dart'
    show ArrayRule, DecimalRule, EmailRule, IntegerRule, NumericRule;
import 'validated_data.dart';

/// A map of rules that is nothing but known texts under plain keys
/// (`{'text': 'required|string|max:255'}`), read once and kept for the next
/// request with the same one: every request brings the same few maps, and the
/// `Validator` made lists, maps and paths of them each time.
///
/// Not exported. A plan only says what passes. For anything else (a value
/// that fails, a rule it does not know, a key with a dot or an asterisk) the
/// caller asks the `Validator`, which alone knows the errors and their words.
/// That a value is then looked at twice cannot be seen: the rules that
/// [validated] runs do nothing but look at the input.
///
/// The others (`exists`, `unique`, `email`) are for a [PlanRun], once all of
/// those have passed: each runs once, in the order of the `Validator`, which
/// gets the answers of those that failed and does not run them again.
final class RulePlan {
  RulePlan._(this._attributes, this._next)
    : _waiting = [
        for (final attribute in _attributes)
          if (attribute._waiting.isNotEmpty) attribute,
      ];

  final List<_Attribute> _attributes;

  /// Those with a rule for a [PlanRun].
  final List<_Attribute> _waiting;

  /// Another plan of the same [_place].
  final RulePlan? _next;

  /// The plan of [rules]; null when it has none, or none yet: the texts are
  /// known only once a `Validator` has read them.
  static RulePlan? of(Map<String, Object> rules) {
    RulePlan? plan;
    var place = 0;
    var i = 0;
    var isKnown = true;
    var isText = true;
    final length = rules.length;
    // Once, and not by an iterator: every request comes through here.
    rules.forEach((key, value) {
      if (!isText) {
        return;
      }
      if (value is! String) {
        isText = false;
        return;
      }
      if (!isKnown) {
        // Whether the rest is text too is all that [_another] has to know.
        return;
      }
      if (i == 0) {
        place = _place(key, value, length);
        plan = _plans[place];
      }
      isKnown = plan?._has(i, key, value, length) ?? false;
      i++;
    });
    return !isText
        ? null
        : isKnown
        ? plan
        : _another(rules, place);
  }

  /// The plans by [_place], as many as it can be, each place with up to
  /// [_mostNext] of them: a text can have a value of the request in it
  /// (`max:7`), so there is no end to the maps there may be.
  static final List<RulePlan?> _plans = List.filled(256, null);
  static const int _mostNext = 4;

  /// The plans kept, and the most there can be.
  @visibleForTesting
  static int get kept {
    var count = 0;
    for (var plan in _plans) {
      for (; plan != null; plan = plan._next) {
        count++;
      }
    }
    return count;
  }

  @visibleForTesting
  static const int mostKept = 256 * (_mostNext + 1);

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

  /// What the rules name of [input], when every one that only looks at it
  /// passes; else null. [input] is only read. It is valid once a [PlanRun]
  /// has found nothing either, where the plan [waits].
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

  /// Whether there are rules for a [PlanRun].
  bool get waits => _waiting.isNotEmpty;

  /// Runs the rules that [validated] left, on the [input] of which it gave
  /// [data]: at once, before anybody else can change that input. It is
  /// copied where a rule is asked after another one has waited: one alone has
  /// read what it needs before its query leaves.
  PlanRun run(
    Map<String, Object?> input,
    ValidatedData data,
    Container? container,
  ) => PlanRun._(
    _waiting,
    _waiting.length == 1 && _waiting[0]._waiting.length == 1
        ? input
        : <String, Object?>{...input},
    data as Map<String, Object?>,
    container,
  );
}

/// The rules of a [RulePlan] that wait, one after the other. The caller awaits
/// each, for it has a future of its own already and this needs none:
///
/// ```dart
/// for (var answer = run.next(); answer != null; answer = run.next()) {
///   run.take(await answer);
/// }
/// ```
final class PlanRun {
  PlanRun._(this._waiting, this._input, this._data, this._container);

  final List<_Attribute> _waiting;

  /// The input, for what a rule reads of other keys. The application may hold
  /// it too, and change it while a rule waits.
  final Map<String, Object?> _input;

  /// What the other rules have passed and the caller gives back: the values
  /// that these rules are asked about, and no others.
  final Map<String, Object?> _data;
  final Container? _container;

  // The attribute, and the rule of it that is next.
  int _at = 0;
  int _next = 0;
  ValidationContext? _context;
  List<Rule>? _failed;

  /// Null when all have passed, else rules for a `Validator` that fail as
  /// those did, for their errors.
  Map<String, Object>? refusals;

  /// The input that was checked, for that `Validator`.
  Map<String, Object?> get checked => {..._input, ..._data};

  /// The answer of the next rule that has to wait for it, for [take]; null
  /// when none is left. One that has its answer at once is taken here.
  Future<String?>? next() {
    while (_at < _waiting.length) {
      final attribute = _waiting[_at];
      final rules = attribute._waiting;
      final context = _context ??= attribute._asked(_data, _input, _container);
      while (context != null && _next < rules.length) {
        final rule = rules[_next++];
        // As in the Validator: no query for what another rule refused.
        if (_failed == null || rule is EmailRule) {
          final answer = rule is EmailRule
              ? rule.answer(context)
              : rule.passes(context);
          if (answer is Future<String?>) {
            return answer;
          }
          take(answer);
        }
      }
      _at++;
      _next = 0;
      _context = null;
      _failed = null;
    }
    return null;
  }

  /// Notes the [failure] that [next] gave, if it was one.
  void take(String? failure) {
    if (failure == null) {
      return;
    }
    final attribute = _waiting[_at];
    final refused = _Refused(attribute._waiting[_next - 1], failure);
    final failed = _failed ??= (refusals ??= {})[attribute.key] = <Rule>[];
    failed.add(refused);
    if (attribute._isBail) {
      _next = attribute._waiting.length;
    }
  }
}

/// [_rule] once it has failed with [_failure], for a `Validator` to write down.
final class _Refused extends Rule {
  _Refused(this._rule, this._failure);

  final Rule _rule;
  final String _failure;

  @override
  String get name => _rule.name;

  @override
  bool get implicit => true;

  @override
  Map<String, Object?> get parameters => _rule.parameters;

  @override
  Map<String, Object?> parametersFor(ValidationContext context) =>
      _rule.parametersFor(context);

  @override
  String? passes(ValidationContext context) => _failure;
}

/// A key of a [RulePlan] and its rules, as `Validator` runs them.
final class _Attribute {
  _Attribute(this.key, this.text, List<Rule> rules)
    : _pattern = PathPattern.ofRule(key),
      _isNullable = rules.any((rule) => rule is NullableRule),
      _isSometimes = rules.any((rule) => rule is SometimesRule),
      _isBail = rules.any((rule) => rule is BailRule),
      _isNumeric = rules.any(
        (rule) =>
            rule is NumericRule || rule is IntegerRule || rule is DecimalRule,
      ),
      _isArray = rules.any((rule) => rule is ArrayRule),
      _always = _those(rules, implicit: true),
      _filled = _those(rules, implicit: false),
      _waiting = List.unmodifiable(rules.where(RuleParser.waits));

  final String key;

  /// The rules as they were written.
  final String text;

  final PathPattern _pattern;
  final bool _isNullable;
  final bool _isSometimes;
  final bool _isBail;
  final bool _isNumeric;
  final bool _isArray;

  /// The rules that run also without a value, and those that need one. Where
  /// all have to pass, their order says nothing.
  final List<Rule> _always;
  final List<Rule> _filled;

  /// The rules for a [PlanRun], in their order.
  final List<Rule> _waiting;

  static List<Rule> _those(List<Rule> rules, {required bool implicit}) =>
      List.unmodifiable([
        for (final rule in rules)
          if (rule is! NullableRule &&
              rule is! SometimesRule &&
              rule is! BailRule &&
              !RuleParser.waits(rule) &&
              rule.implicit == implicit)
            rule,
      ]);

  ValidationContext _context(
    Object? value,
    Map<String, Object?> input, {
    required bool present,
    Container? container,
  }) => ValidationContext.at(
    path: _pattern.own,
    rulePattern: _pattern,
    value: value,
    present: present,
    data: input,
    container: container,
    numeric: _isNumeric,
    isArray: _isArray,
  );

  /// The context of the rules that wait; null when [data] has nothing for them.
  ValidationContext? _asked(
    Map<String, Object?> data,
    Map<String, Object?> input,
    Container? container,
  ) {
    final value = data[key];
    return value == null && (_isNullable || !data.containsKey(key)) ||
            value is String && isBlank(value)
        ? null
        : _context(value, input, present: true, container: container);
  }

  bool _passes(
    Object? value,
    Map<String, Object?> input, {
    required bool present,
  }) {
    if (!present && _isSometimes) {
      return true;
    }
    final context = _context(value, input, present: present);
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
