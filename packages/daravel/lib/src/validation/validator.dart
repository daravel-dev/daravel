import 'dart:async';

import 'package:meta/meta.dart';

import '../foundation/container.dart';
import 'input_path.dart';
import 'messages.dart';
import 'object_rules.dart';
import 'rule.dart';
import 'rule_parser.dart';
import 'rules.dart' show BooleanRule, ExcludeRule, IntegerRule, NumericRule;
import 'validated_data.dart';
import 'validation_exception.dart';

/// Validates a map of input against rules (BLUEPRINT_V2 §7.4).
///
/// Rule keys may contain `*` wildcards (`items.*.id`); each concrete
/// attribute present in the input is validated separately and errors are
/// reported under the concrete path (`items.2.id`). Semantics follow
/// Laravel: implicit rules (`required*`, `present`, `prohibited`) always run;
/// other rules are skipped for absent attributes and empty strings;
/// `nullable` stops on `null`; `sometimes` skips absent attributes; `bail`
/// stops after the first failure of an attribute.
final class Validator {
  /// Validates [data] against [rules] (strings, [Rule]s or `RuleBuilder`s per
  /// key), with custom messages and attribute names.
  Validator(
    this.data,
    Map<String, Object> rules, {
    this.messages = const <String, String>{},
    this.attributes = const <String, String>{},
    this.container,
    this.locale = 'en',
    this.stopOnFirstFailure = false,
  }) : rules = RuleParser.parseMap(rules);

  /// The input being validated.
  final Map<String, Object?> data;

  /// The parsed rules by key.
  final Map<String, List<Rule>> rules;

  /// The attributes (and patterns) with a `boolean` rule after `when`,
  /// `unless` and `forEach` are expanded, as Laravel's
  /// `shouldConvertToBoolean` reads `$this->rules` once they are; filled
  /// by [run].
  Set<String> _booleans = const <String>{};

  /// Custom messages keyed by `attribute.rule` or `rule`.
  final Map<String, String> messages;

  /// Display names for attributes (`email` → `email address`), by the
  /// attribute (`items.0.price`) or its rule key (`items.*.price`). An
  /// attribute without one is named by the application's translation line
  /// `validation.attributes.<attribute>` in [locale], else by itself with
  /// `_` as spaces ([ValidationContext.displayName]).
  final Map<String, String> attributes;

  /// The container rules resolve services from (`unique`, `exists`).
  final Container? container;

  /// The locale of the messages.
  final String locale;

  /// Whether validation stops at the first failing attribute.
  final bool stopOnFirstFailure;

  final List<FutureOr<void> Function(Validator validator)> _after = [];
  Map<String, List<String>>? _errors;

  /// Registers a hook run after all rules (may add errors via [addError]).
  Validator after(FutureOr<void> Function(Validator validator) hook) {
    _after.add(hook);
    return this;
  }

  /// Adds a literal error message for [attribute].
  void addError(String attribute, String message) =>
      (_errors ??= {}).putIfAbsent(attribute, () => []).add(message);

  /// Errors from the last [run] (empty when valid).
  Map<String, List<String>> get errors {
    final errors = _errors;
    return errors == null || errors.isEmpty
        ? const {}
        : Map.unmodifiable(errors);
  }

  final Map<String, List<String>> _failed = {};

  /// The rules that failed in the last [run], by attribute: rule names
  /// only, never the input. Laravel's `$validator->failed()` keys each
  /// failure by its rule class name with its parameters
  /// (`['email' => ['Required' => []]]`); this lists the rule names as
  /// written (`{'email': ['required']}`). An error added with [addError]
  /// has no rule and is not listed.
  Map<String, List<String>> failed() => {
    for (final entry in _failed.entries) entry.key: List.of(entry.value),
  };

  /// Runs validation and returns the errors (empty when valid).
  Future<Map<String, List<String>>> run() async {
    final waiting = _run();
    if (waiting is Future<void>) {
      await waiting;
    }
    return errors;
  }

  /// [run] without its answer: a future only when a rule gives one or there
  /// is a hook.
  FutureOr<void> _run() {
    _errors = null;
    _failed.clear();
    _excluded.clear();
    _nestedPatterns.clear();
    _input = data;
    _memo = {};
    final plan = _planned();
    final waiting = _next(plan);
    return waiting is Future<void> || _after.isNotEmpty
        ? _finish(plan, waiting)
        : null;
  }

  /// The attributes to validate, in order, each with its rules.
  _Plan _planned() {
    var expanding = false;
    var boolean = false;
    for (final list in rules.values) {
      for (var i = 0; i < list.length; i++) {
        final rule = list[i];
        expanding = expanding || rule is ExpandingRule;
        boolean = boolean || rule is BooleanRule;
      }
    }
    final plan = _Plan();
    // Laravel's filterConditionalRules: `when`/`unless` are decided once,
    // on the whole input, before any rule runs.
    final resolved = !expanding
        ? rules
        : {
            for (final MapEntry(:key, :value) in rules.entries)
              key: _resolveConditionals(value, key),
          };
    // Laravel's explodeWildcardRules: every `forEach` is compiled before
    // any rule runs, so a dependent rule (`required_if:flag,true`) sees a
    // `boolean` rule whichever `when` or `forEach` gave it.
    for (final MapEntry(:key, value: list) in resolved.entries) {
      final pattern = PathPattern.ofRule(key);
      if (!expanding && !pattern.hasAsterisk) {
        plan.attributes.add(_Planned(pattern.own, pattern, list));
        continue;
      }
      for (final path in _attributes(pattern)) {
        _plan(path, pattern, list, plan.attributes);
      }
    }
    _booleans = !expanding && !boolean
        ? const {}
        : {
            for (final _Planned(:path, :pattern, :rules) in plan.attributes)
              // Laravel's shouldConvertToBoolean compares the whole rule string
              // with `boolean`, so a `boolean:strict` field is not one.
              if (_hasBoolean(rules)) ...[path.dotted, pattern.written],
          };
    return plan;
  }

  /// Validates the attributes of [plan] that are left, up to the first that
  /// gives a future. [_stops] is asked after each, never in front of the
  /// first: a `when` or `forEach` callback can have added an error already.
  FutureOr<void> _next(_Plan plan) {
    final attributes = plan.attributes;
    while (plan.next < attributes.length) {
      final _Planned(:path, :pattern, :rules) = attributes[plan.next++];
      if (_isExcluded(path)) {
        continue;
      }
      final waiting = _validateAttribute(path, pattern, rules);
      if (waiting is Future<void>) {
        return waiting;
      }
      if (_stops) {
        break;
      }
    }
    return null;
  }

  /// The rest of a run that has to wait, for [waiting] first.
  Future<void> _finish(_Plan plan, FutureOr<void> waiting) async {
    while (waiting is Future<void>) {
      await waiting;
      waiting = _stops ? null : _next(plan);
    }
    for (final hook in _after) {
      await hook(this);
    }
  }

  bool get _stops => stopOnFirstFailure && (_errors?.isNotEmpty ?? false);

  /// Whether every rule passes.
  Future<bool> passes() async => (await run()).isEmpty;

  /// Whether any rule fails.
  Future<bool> fails() async => !(await passes());

  /// Runs validation and throws [ValidationException] on failure; returns
  /// only the validated attributes otherwise.
  Future<ValidatedData> validate() async {
    final errors = await run();
    if (errors.isNotEmpty) {
      throw ValidationException(errors);
    }
    return validated();
  }

  /// [validate], at once when no rule gives a future and there is no hook.
  @internal
  FutureOr<ValidatedData> validateNow() {
    final waiting = _run();
    return waiting is Future<void> ? waiting.then((_) => _answer()) : _answer();
  }

  ValidatedData _answer() {
    final errors = _errors;
    if (errors != null && errors.isNotEmpty) {
      throw ValidationException(errors);
    }
    return validated();
  }

  /// The subset of [data] covered by rules, keeping nested structure: each
  /// level has the shape it has in [data] (a map stays a map, its keys as
  /// sent; a list stays a list), so a key the client sent never decides
  /// the length of a list.
  ValidatedData validated() {
    final result = <String, Object?>{};
    for (final key in rules.keys) {
      _addValidated(result, PathPattern.ofRule(key));
    }
    for (final pattern in _nestedPatterns) {
      _addValidated(result, pattern);
    }
    return ValidatedData(result);
  }

  /// Puts what [pattern] matches in the input into [result].
  void _addValidated(Map<String, Object?> result, PathPattern pattern) {
    if (_excluded.isEmpty) {
      try {
        _picked(_input, pattern.segments, 0, result);
        return;
      } on UnsupportedError {
        // An input that cannot be changed, which a rule on a whole level put
        // into [result]: below, which meets the outermost such level first.
      }
    }
    for (final path in _attributes(pattern)) {
      if (!_isExcluded(path) && path.lookup(_input).found) {
        _assign(result, _input, path);
      }
    }
  }

  /// The attributes of the input that [pattern] matches, each as the path
  /// it was found at: a key that holds a dot or an asterisk is one key, as
  /// Laravel's `Validator::parseData` makes it with placeholders, for every
  /// lookup of the attribute and its place in [validated]. Its error key
  /// is the keys joined with dots, as Laravel writes them back.
  List<InputPath> _attributes(PathPattern pattern) => pattern.expand(_input);

  /// [data] without the excluded attributes, as Laravel's `removeAttribute`:
  /// a later rule sees them as missing. [data] itself stays as given.
  late Map<String, Object?> _input = data;

  // ValidationContext.memo, one per run.
  Map<Object, Object?> _memo = {};
  final Set<InputPath> _excluded = <InputPath>{};

  /// The attributes `forEachNested` gave rules in the last [run]
  /// (`items.2.meta`); [validated] includes them, as Laravel merges
  /// compiled rules into the validator's rules.
  final Set<PathPattern> _nestedPatterns = <PathPattern>{};

  /// How deep `when`, `unless` and `forEach` may nest in one another. Laravel
  /// sets no limit; one here turns a `forEach` callback that returns itself
  /// into an error naming the attribute instead of an endless loop. The
  /// nesting comes from the application's rules, never from the input.
  static const int maxRuleNesting = 8;

  void _checkNesting(int depth, String pattern) {
    if (depth >= maxRuleNesting) {
      throw StateError(
        'The rules of [$pattern] nest when/unless/forEach more than '
        '$maxRuleNesting levels deep; a forEach callback that returns '
        'forEach again does this.',
      );
    }
  }

  List<Rule> _resolveConditionals(
    List<Rule> list,
    String pattern, [
    int depth = 0,
  ]) {
    var conditional = false;
    for (final rule in list) {
      conditional = conditional || rule is ConditionalRule;
    }
    if (!conditional) {
      return list;
    }
    _checkNesting(depth, pattern);
    return [
      for (final rule in list)
        if (rule is ConditionalRule)
          ..._resolveConditionals(rule.choose(data), pattern, depth + 1)
        else
          rule,
    ];
  }

  /// Adds [list] on the attribute at [path] to [plan], with each `forEach`
  /// compiled for its value first (Laravel's explodeWildcardRules): the
  /// rules it gives the element run with the others, then the rules it
  /// gives the element's keys, in the order Laravel merges them.
  void _plan(
    InputPath path,
    PathPattern pattern,
    List<Rule> list,
    List<_Planned> plan, [
    int depth = 0,
  ]) {
    var each = false;
    for (final rule in list) {
      each = each || rule is ForEachRule;
    }
    if (!each) {
      plan.add(_Planned(path, pattern, list));
      return;
    }
    _checkNesting(depth, pattern.written);
    final ForEachItem item = (
      value: path.lookup(_input).value,
      attribute: path.dotted,
      parent: path.length == 1 ? null : path.parent.lookup(_input).value,
      input: data,
    );
    final own = <Rule>[];
    final nested = <String, List<Rule>>{};
    for (final rule in list) {
      if (rule is! ForEachRule) {
        own.add(rule);
        continue;
      }
      final compiled = rule.compile(item);
      own.addAll(
        _resolveConditionals(compiled.own, pattern.written, depth + 1),
      );
      for (final MapEntry(:key, :value) in compiled.nested.entries) {
        (nested[key] ??= []).addAll(
          _resolveConditionals(value, '${pattern.written}.$key', depth + 1),
        );
      }
    }
    _plan(path, pattern, own, plan, depth + 1);
    for (final MapEntry(:key, value: rules) in nested.entries) {
      final below = PathPattern.exact(path).append(key);
      _nestedPatterns.add(below);
      for (final concrete in _attributes(below)) {
        _plan(concrete, pattern.append(key), rules, plan, depth + 1);
      }
    }
  }

  bool _isExcluded(InputPath path) => path.isAtOrBelowAny(_excluded);

  void _exclude(InputPath path) {
    _excluded.add(path);
    _input = _without(_input, path, 0) as Map<String, Object?>;
  }

  /// Copies [source] along [path] from its segment [at] on, so nothing the
  /// caller holds changes. An element of a list stays, or the indexes
  /// after it would shift.
  static Object? _without(Object? source, InputPath path, int at) {
    final segment = path.segments[at];
    final last = at == path.length - 1;
    if (source is Map<String, Object?> && source.containsKey(segment.key)) {
      final copy = {...source};
      if (last) {
        copy.remove(segment.key);
      } else {
        copy[segment.key] = _without(source[segment.key], path, at + 1);
      }
      return copy;
    }
    if (source is List<Object?> && !last) {
      final index = segment.indexIn(source.length);
      if (index != null) {
        return [...source]..[index] = _without(source[index], path, at + 1);
      }
    }
    return source;
  }

  static bool _hasBoolean(List<Rule> rules) {
    for (final rule in rules) {
      if (rule is BooleanRule && !rule.strict) {
        return true;
      }
    }
    return false;
  }

  /// Runs [ruleList] on the attribute at [path]: a future only when one of
  /// the rules gives one.
  FutureOr<void> _validateAttribute(
    InputPath path,
    PathPattern pattern,
    List<Rule> ruleList,
  ) {
    final (found: present, :value) = path.lookup(_input);
    var nullable = false;
    var sometimes = false;
    var bail = false;
    // Laravel's hasRule($attribute, $this->numericRules): size rules then
    // measure a string by its numeric value.
    var numeric = false;
    for (var i = 0; i < ruleList.length; i++) {
      final rule = ruleList[i];
      nullable = nullable || rule is NullableRule;
      sometimes = sometimes || rule is SometimesRule;
      bail = bail || rule is BailRule;
      numeric = numeric || rule is NumericRule || rule is IntegerRule;
    }

    if (sometimes && !present) {
      return null;
    }
    // Nothing in it changes while the rules of one attribute run: the only
    // one that changes the input (`exclude`) ends them.
    final context = ValidationContext.at(
      path: path,
      rulePattern: pattern,
      value: value,
      present: present,
      data: _input,
      container: container,
      locale: locale,
      numeric: numeric,
      booleans: _booleans,
      attributeNames: attributes,
      memo: _memo,
    );
    return _runRules(
      ruleList,
      0,
      path,
      context,
      nullable: nullable,
      bail: bail,
    );
  }

  /// Runs [ruleList] from the rule at [from] on.
  FutureOr<void> _runRules(
    List<Rule> ruleList,
    int from,
    InputPath path,
    ValidationContext context, {
    required bool nullable,
    required bool bail,
  }) {
    final ValidationContext(:attribute, :present, :value) = context;
    final isEmptyString = value is String && value.trim().isEmpty;

    for (var i = from; i < ruleList.length; i++) {
      final rule = ruleList[i];
      if (rule is NullableRule || rule is SometimesRule || rule is BailRule) {
        continue;
      }
      if (!rule.implicit) {
        if (!present || isEmptyString) {
          continue;
        }
        if (value == null && nullable) {
          continue;
        }
      }
      // Laravel's hasNotFailedPreviousRuleIfPresenceRule: no query for an
      // attribute that already failed another rule.
      if (_errors != null &&
          (rule.name == 'unique' || rule.name == 'exists') &&
          (_errors?[attribute]?.isNotEmpty ?? false)) {
        continue;
      }
      final failure = rule.passes(context);
      if (failure == null) {
        continue;
      }
      if (failure is Future<String?>) {
        return _runRest(
          failure,
          ruleList,
          i,
          path,
          context,
          nullable: nullable,
          bail: bail,
        );
      }
      if (_ends(failure, rule, path, context, bail: bail)) {
        return null;
      }
    }
    return null;
  }

  // The rules from the one at [at] on, which gave [failure]. Its closure is
  // not in the loop of [_runRules], where each rule would pay for it.
  Future<void> _runRest(
    Future<String?> failure,
    List<Rule> ruleList,
    int at,
    InputPath path,
    ValidationContext context, {
    required bool nullable,
    required bool bail,
  }) {
    final rule = ruleList[at];
    return failure.then(
      (failure) => _ends(failure, rule, path, context, bail: bail)
          ? null
          : _runRules(
              ruleList,
              at + 1,
              path,
              context,
              nullable: nullable,
              bail: bail,
            ),
    );
  }

  /// Notes the [failure] of [rule], if it failed, and whether the rules
  /// after it are left out.
  bool _ends(
    String? failure,
    Rule rule,
    InputPath path,
    ValidationContext context, {
    required bool bail,
  }) {
    if (failure == null) {
      return false;
    }
    if (ExcludeRule.names.contains(rule.name)) {
      _exclude(path);
      return true;
    }
    final attribute = context.attribute;
    addError(attribute, _message(failure, context, rule));
    _failed.putIfAbsent(attribute, () => []).add(rule.name);
    // Laravel's shouldStopValidating: `bail` stops at any failure; a
    // failed rule of Laravel's $implicitRules stops too, since the other
    // rules would only describe the empty field again ("must be a
    // string" after "is required").
    return bail || laravelImplicitRules.contains(rule.name);
  }

  String _message(String key, ValidationContext context, Rule rule) {
    final ValidationContext(:attribute, :pattern) = context;
    final display = context.ownDisplayName;
    final override = messages.isEmpty
        ? null
        : messages['$attribute.${rule.name}'] ??
              (context.matchesRuleKey
                  ? messages['$pattern.${rule.name}']
                  : null) ??
              messages[rule.name] ??
              messages[key];
    return ValidationMessages.resolve(
      key,
      locale: locale,
      attribute: display,
      parameters: rule.parametersFor(context),
      overrides: override == null ? const {} : {key: override},
    );
  }

  static const Object _nothing = _Nothing();

  /// [_assign] for every path below [source] that the [segments] from [at]
  /// on match (null is a wildcard), in one walk: what [target], which holds
  /// what other rules gave this level, or null, becomes. [_nothing] when no
  /// path is there.
  static Object? _picked(
    Object? source,
    List<PathSegment?> segments,
    int at,
    Object? target,
  ) {
    if (at == segments.length) {
      return source;
    }
    final segment = segments[at];
    var level = target;
    var found = false;
    if (source is Map<Object?, Object?>) {
      if (segment != null) {
        return _pickedKey(source, segment.key, segments, at, target);
      }
      for (final key in source.keys) {
        final text = key is String ? key : '$key';
        final next = _pickedKey(source, text, segments, at, level);
        if (!identical(next, _nothing)) {
          level = next;
          found = true;
        }
      }
    } else if (source is List<Object?>) {
      final only = segment?.indexIn(source.length);
      if (segment != null && only == null) {
        return _nothing;
      }
      final end = only == null ? source.length : only + 1;
      for (var i = only ?? 0; i < end; i++) {
        final into = level;
        final below = _picked(
          source[i],
          segments,
          at + 1,
          into is List<Object?> && i < into.length ? into[i] : null,
        );
        if (identical(below, _nothing)) {
          continue;
        }
        found = true;
        final list = level ??= <Object?>[];
        if (list is List<Object?>) {
          while (list.length <= i) {
            list.add(null);
          }
          list[i] = below;
        }
      }
    }
    return found ? level : _nothing;
  }

  /// [_picked] for the one [key] of [source].
  static Object? _pickedKey(
    Map<Object?, Object?> source,
    String key,
    List<PathSegment?> segments,
    int at,
    Object? target,
  ) {
    final value = source[key];
    if (value == null && !source.containsKey(key)) {
      return _nothing;
    }
    final below = at + 1 == segments.length
        ? value
        : _picked(
            value,
            segments,
            at + 1,
            // Only a map that takes the key is written to, and nothing below
            // one that does not: that is the input itself.
            target is Map<String, Object?> ? target[key] : null,
          );
    if (identical(below, _nothing)) {
      return _nothing;
    }
    final level = target ?? <String, Object?>{};
    if (level is Map<String, Object?>) {
      level[key] = below;
    }
    return level;
  }

  /// Puts the value at [path] of [input] into [target], building each level
  /// as it is in [input]: where [input] has a map, [target] gets a map with
  /// the key as sent; where it has a list, a list, at an index that exists
  /// in it (the gaps of what was not validated are `null`, as before).
  /// Nothing here reads a map key as a number: a list is never longer than
  /// the list it comes from.
  static void _assign(
    Map<String, Object?> target,
    Map<String, Object?> input,
    InputPath path,
  ) {
    Object current = target;
    Object? source = input;
    for (var i = 0; i < path.length; i++) {
      final segment = path.segments[i].key;
      final last = i == path.length - 1;
      final Object? child;
      final int? index;
      switch (source) {
        case final Map<Object?, Object?> map:
          child = map[segment];
          index = null;
        case final List<Object?> list:
          index = path.segments[i].indexIn(list.length);
          if (index == null) {
            return;
          }
          child = list[index];
        default:
          return;
      }
      Object? put(Object? existing) => last
          ? child
          : existing ??
                (child is List<Object?> ? <Object?>[] : <String, Object?>{});
      switch (current) {
        case final Map<String, Object?> map when index == null:
          final next = map[segment] = put(map[segment]);
          if (last || next == null) {
            return;
          }
          current = next;
        case final List<Object?> list when index != null:
          while (list.length <= index) {
            list.add(null);
          }
          final next = list[index] = put(list[index]);
          if (last || next == null) {
            return;
          }
          current = next;
        default:
          return;
      }
      source = child;
    }
  }

  /// Expands a wildcard [pattern] against [data] into concrete attributes.
  /// Patterns without `*` are returned unchanged.
  ///
  /// An empty key is a key (`{"": {"role": …}}` against `*.role` is
  /// `.role`, as Laravel's `Arr::dot` writes it, `Arr.php` 12.x :184-206),
  /// not the absence of a prefix.
  static List<String> expandPattern(Object? data, String pattern) => [
    for (final path in PathPattern.parse(pattern).expand(data)) path.dotted,
  ];
}

/// One attribute and the rules it runs, once `when`, `unless` and `forEach`
/// are expanded. A class, not a record: the runtime looks up the type of a
/// record each time a list takes or gives one.
final class _Planned {
  _Planned(this.path, this.pattern, this.rules);

  final InputPath path;
  final PathPattern pattern;
  final List<Rule> rules;
}

/// Of a class of its own, so that nothing in an input is identical to it, as
/// a `const Object()` would be.
final class _Nothing {
  const _Nothing();
}

/// The attributes of one run and how far it is.
final class _Plan {
  final List<_Planned> attributes = [];
  int next = 0;
}

/// Laravel's `Validator::$implicitRules` (laravel/framework 8 to 13, the
/// same list), by rule name: a failure of one of these ends the
/// validation of its attribute. `prohibited` is not one of them.
const Set<String> laravelImplicitRules = {
  'accepted',
  'accepted_if',
  'declined',
  'declined_if',
  'filled',
  'missing',
  'missing_if',
  'missing_unless',
  'missing_with',
  'missing_with_all',
  'present',
  'present_if',
  'present_unless',
  'present_with',
  'present_with_all',
  'required',
  'required_if',
  'required_if_accepted',
  'required_if_declined',
  'required_unless',
  'required_with',
  'required_with_all',
  'required_without',
  'required_without_all',
};
