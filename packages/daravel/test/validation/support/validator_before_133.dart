// The validator as it was before 1.33 (that of 1.32.0), with the expansion and
// the lookup of `input_path.dart` it stood on: what
// `validator_before_133_test.dart` compares today's with. It waits only for a
// rule that gives a future, as today's, so that both see a change of the caller
// at the same moment. What else is not as it was, a fault mended since, is
// marked with a comment starting `Not as it was:`. Not to be kept in step with
// it.
import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/input_path.dart';
import 'package:daravel/src/validation/rule.dart' show BooleanFields, isBlank;
import 'package:daravel/src/validation/validated_shape.dart';

/// One attribute and the rules it runs, once `when`, `unless` and `forEach`
/// are expanded.
///
/// [patterns] holds the key each of [rules] was written under where they
/// come from several; null when all are from [pattern].
typedef _Planned = ({
  InputPath path,
  PathPattern pattern,
  List<Rule> rules,
  List<PathPattern>? patterns,
});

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

  /// The attributes with a `boolean` rule after `when`,
  /// `unless` and `forEach` are expanded, as Laravel's
  /// `shouldConvertToBoolean` reads `$this->rules` once they are; filled
  /// by [run].
  BooleanFields? _booleans;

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
  void addError(String attribute, String message) {
    // Not as it was: a message an attribute has already is not said again
    // (1.34).
    final messages = (_errors ??= {}).putIfAbsent(attribute, () => []);
    if (!messages.contains(message)) {
      messages.add(message);
    }
  }

  /// Errors from the last [run] (empty when valid).
  Map<String, List<String>> get errors => Map.unmodifiable(_errors ?? const {});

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

  bool _running = false;

  /// Runs validation and returns the errors (empty when valid).
  ///
  /// The answer is held by this validator ([errors], [failed],
  /// [validated]), so a run begun while another is under way is a
  /// [StateError]: make a validator for each.
  Future<Map<String, List<String>>> run() => _runTo(null);

  Future<Map<String, List<String>>> _runTo(void Function()? ended) async {
    if (_running) {
      throw StateError(
        'This validator is still running. Its errors and validated data are '
        'those of one run: await it first, or make another Validator.',
      );
    }
    _running = true;
    try {
      return await _run(ended);
    } finally {
      _running = false;
    }
  }

  Future<Map<String, List<String>>> _run(void Function()? ended) async {
    _errors = {};
    _failed.clear();
    _excluded.clear();
    _nestedPatterns.clear();
    _parents.clear();
    _unnamed.clear();
    _input = data;
    // Laravel's filterConditionalRules: `when`/`unless` are decided once,
    // on the whole input, before any rule runs.
    final resolved = _resolved = {
      for (final MapEntry(:key, :value) in rules.entries)
        key: _resolveConditionals(value, key),
    };
    // Laravel's explodeWildcardRules: every `forEach` is compiled before
    // any rule runs, so a dependent rule (`required_if:flag,true`) sees a
    // `boolean` rule whichever `when` or `forEach` gave it.
    var plan = <_Planned>[];
    final patterns = <PathPattern>[];
    for (final MapEntry(:key, value: list) in resolved.entries) {
      final pattern = PathPattern.parse(key);
      patterns.add(pattern);
      for (final path in _attributes(pattern)) {
        _plan(path, pattern, list, plan);
      }
    }
    if (_unnamed.isNotEmpty) {
      _unnamed.removeAll([for (final planned in plan) planned.path]);
    }
    if (_nestedPatterns.isNotEmpty || _anyMeet(patterns)) {
      plan = _merged(plan);
    }
    _booleans = BooleanFields({
      for (final (:path, :rules, pattern: _, patterns: _) in plan)
        // Laravel's shouldConvertToBoolean compares the whole rule string
        // with `boolean`, so a `boolean:strict` field is not one.
        if (rules.any((rule) => rule is BooleanRule && !rule.strict)) path,
    });
    for (final planned in plan) {
      if (_isExcluded(planned.path)) {
        continue;
      }
      final waiting = _validateAttribute(planned);
      if (waiting is Future<void>) {
        await waiting;
      }
      if (stopOnFirstFailure && _errors!.isNotEmpty) {
        break;
      }
    }
    for (final hook in _after) {
      await hook(this);
    }
    ended?.call();
    return errors;
  }

  /// Whether every rule passes.
  Future<bool> passes() async => (await run()).isEmpty;

  /// Whether any rule fails.
  Future<bool> fails() async => !(await passes());

  /// Runs validation and throws [ValidationException] on failure; returns
  /// only the validated attributes otherwise.
  Future<ValidatedData> validate() async {
    // Not as it was: the data is read as the run ends, not when its caller
    // goes on (1.37).
    late ValidatedData read;
    final errors = await _runTo(() {
      if (_errors!.isEmpty) {
        read = validated();
      }
    });
    if (errors.isNotEmpty) {
      throw ValidationException(errors);
    }
    return read;
  }

  static bool _excludesUnvalidated = true;

  /// Makes [validated] give an array whole when it has rules below it
  /// (`'user': 'array', 'user.name': 'string'`), its other keys included.
  /// For every validator of the isolate: call it in the `boot` of a provider
  /// (Laravel's `Validator::includeUnvalidatedArrayKeys()`).
  static void includeUnvalidatedArrayKeys() => _excludesUnvalidated = false;

  /// The default: [validated] gives an array with rules below it with the
  /// keys that have rules (Laravel's
  /// `Validator::excludeUnvalidatedArrayKeys()`).
  static void excludeUnvalidatedArrayKeys() => _excludesUnvalidated = true;

  /// What the rules name of [data], keeping nested structure: each level has
  /// the shape it has in [data] (a map stays a map, its keys as sent; a list
  /// stays a list), so a key the client sent never decides the length of a
  /// list.
  ///
  /// An attribute whose rule is `array`, `list` or `map` is given whole
  /// where no rule is below it, else with the keys that have rules, as in
  /// Laravel ([includeUnvalidatedArrayKeys] turns that off). `array:a,b`
  /// names its keys, and a parent without one of these rules (`required`
  /// alone) is named whole.
  ValidatedData validated() {
    final resolved = _resolved ?? rules;
    final input = _input;
    if (_nestedPatterns.isEmpty &&
        !resolved.keys.any((key) => key.contains('.') || key == '*')) {
      // Each key names one attribute, whole.
      final result = <String, Object?>{};
      for (final key in resolved.keys) {
        final value = input[key];
        if (value != null || input.containsKey(key)) {
          result[key] = value;
        }
      }
      return ValidatedData(result);
    }
    final shape = ValidatedShape(
      unnamed: _excludesUnvalidated ? _unnamed : const {},
      parents: _excludesUnvalidated ? _parents : const {},
      wholeParents: !_excludesUnvalidated,
    );
    for (final path in _excluded) {
      shape.leaveOut(
        path,
        gap:
            path.length > 1 &&
            _lookup(path.parent, input).value is ListWithGaps,
      );
    }
    for (final MapEntry(:key, value: list) in resolved.entries) {
      shape.add(
        PathPattern.parse(key),
        parent: list.any(_namesChildren),
        // Not as it was: with other rules beside it too (1.34).
        leavesOut: list.any(_leavesOut),
      );
    }
    for (final pattern in _nestedPatterns) {
      shape.add(pattern);
    }
    return ValidatedData(shape.of(input));
  }

  static bool _leavesOut(Rule rule) =>
      rule is ExcludeRule && rule.name == 'exclude';

  /// Whether [rule] says of a map or list only that it is one, so rules
  /// below it name what is given of it.
  static bool _namesChildren(Rule rule) => switch (rule) {
    ArrayRule(:final keys) => keys == null,
    ListRule() || MapRule() => true,
    _ => false,
  };

  /// The attributes of the input that [pattern] matches, each as the path
  /// it was found at: a key that holds a dot or an asterisk is one key, as
  /// Laravel's `Validator::parseData` makes it with placeholders, for every
  /// lookup of the attribute and its place in [validated]. Its error key
  /// is the keys joined with dots, as Laravel writes them back.
  List<InputPath> _attributes(PathPattern pattern) => _expand(pattern, _input);

  /// [data] without the excluded attributes, as Laravel's `removeAttribute`:
  /// a later rule sees them as missing. [data] itself stays as given.
  late Map<String, Object?> _input = data;

  // ValidationContext.memo, one per run: keyed by the errors map, which
  // each run makes anew.
  final Expando<Map<Object, Object?>> _memos = Expando();
  final Set<InputPath> _excluded = <InputPath>{};

  /// The attributes `forEachNested` gave rules in the last [run]
  /// (`items.2.meta`); [validated] includes them, as Laravel merges
  /// compiled rules into the validator's rules.
  final Set<PathPattern> _nestedPatterns = <PathPattern>{};

  /// The rules of the last [run], `when` and `unless` decided.
  Map<String, List<Rule>>? _resolved;

  /// The attributes a `forEach` of the last [run] gave a rule that
  /// [_namesChildren].
  final Set<InputPath> _parents = <InputPath>{};

  /// The attributes that got rules for their keys from a `forEachNested` of
  /// the last [run], and none of their own.
  final Set<InputPath> _unnamed = <InputPath>{};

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
    if (!list.any((rule) => rule is ConditionalRule)) {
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
    if (!list.any((rule) => rule is ForEachRule)) {
      if (depth > 0 && list.any(_namesChildren)) {
        _parents.add(path);
      }
      plan.add((path: path, pattern: pattern, rules: list, patterns: null));
      return;
    }
    _checkNesting(depth, pattern.written);
    final ForEachItem item = (
      value: _lookup(path, _input).value,
      attribute: path.dotted,
      parent: path.length == 1 ? null : _lookup(path.parent, _input).value,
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
    if (own.isEmpty && nested.isNotEmpty) {
      _unnamed.add(path);
    } else {
      _plan(path, pattern, own, plan, depth + 1);
    }
    for (final MapEntry(:key, value: rules) in nested.entries) {
      final below = PathPattern.exact(path).append(key);
      _nestedPatterns.add(below);
      for (final concrete in _attributes(below)) {
        _plan(concrete, pattern.append(key), rules, plan, depth + 1);
      }
    }
  }

  /// Whether two of the [patterns], no two the same, can name one attribute:
  /// read from the keys alone, for the attributes may be many.
  static bool _anyMeet(List<PathPattern> patterns) {
    for (var i = 0; i < patterns.length; i++) {
      if (!patterns[i].hasAsterisk) {
        continue;
      }
      for (var j = 0; j < patterns.length; j++) {
        if (j != i && patterns[i].meets(patterns[j])) {
          return true;
        }
      }
    }
    return false;
  }

  /// [plan] with the rules that several keys give one attribute put
  /// together, where the first of them stands (Laravel's
  /// `mergeRulesForAttribute`).
  static List<_Planned> _merged(List<_Planned> plan) {
    final byPath = <InputPath, _Planned>{};
    for (final next in plan) {
      final first = byPath[next.path];
      byPath[next.path] = first == null
          ? next
          : (
              path: first.path,
              pattern: first.pattern,
              rules: [...first.rules, ...next.rules],
              patterns: [
                ...first.patterns ??
                    List.filled(first.rules.length, first.pattern),
                for (final _ in next.rules) next.pattern,
              ],
            );
    }
    return byPath.length == plan.length ? plan : [...byPath.values];
  }

  bool _isExcluded(InputPath path) => path.isAtOrBelowAny(_excluded);

  void _exclude(InputPath path) {
    _excluded.add(path);
    _input = _without(_input, path, 0) as Map<String, Object?>;
  }

  /// Copies [source] along [path] from its segment [at] on, so nothing the
  /// caller holds changes. An element of a list leaves a gap, or the
  /// indexes after it would shift.
  static Object? _without(Object? source, InputPath path, int at) {
    final segment = path.segments[at];
    final last = at == path.length - 1;
    // Not as it was: a map with another type of keys too (1.36.2).
    if (source is Map<Object?, Object?> && source.containsKey(segment.key)) {
      final copy = source is Map<String, Object?>
          ? <String, Object?>{...source}
          : <Object?, Object?>{...source};
      if (last) {
        copy.remove(segment.key);
      } else {
        copy[segment.key] = _without(source[segment.key], path, at + 1);
      }
      return copy;
    }
    if (source is List<Object?>) {
      final index = segment.indexIn(source.length);
      if (index != null) {
        return last
            ? ListWithGaps.at(source, index)
            : (ListWithGaps.copy(source)
                ..[index] = _without(source[index], path, at + 1));
      }
    }
    return source;
  }

  FutureOr<void> _validateAttribute(_Planned planned) {
    final (:path, :pattern, rules: ruleList, :patterns) = planned;
    final attribute = path.dotted;
    final (found: present, :value) = _lookup(path, _input);
    final nullable = ruleList.any((r) => r is NullableRule);
    final sometimes = ruleList.any((r) => r is SometimesRule);
    final bail = ruleList.any((r) => r is BailRule);
    // Laravel's hasRule($attribute, $this->numericRules): size rules then
    // measure a string by its numeric value.
    // Not as it was: beside `decimal` too (1.34).
    final numeric = ruleList.any(
      (r) => r is NumericRule || r is IntegerRule || r is DecimalRule,
    );

    if (sometimes && !present) {
      return null;
    }
    // Not as it was: the spaces of Unicode are text for the rules (1.34).
    final isEmptyString = value is String && isBlank(value);

    bool ends(String? failure, ValidationContext context, Rule rule) {
      if (failure != null && ExcludeRule.names.contains(rule.name)) {
        _exclude(path);
        return true;
      }
      if (failure != null) {
        // Not as it was: the size beside `array` or `list` is one of items
        // (1.38).
        final kind = failure.split('.').last;
        final ofItems =
            !numeric &&
            failure == '${rule.name}.$kind' &&
            const {'numeric', 'string', 'file'}.contains(kind) &&
            !(kind == 'numeric' && RegExp('^[gl]t').hasMatch(rule.name)) &&
            ruleList.any((r) => r is ArrayRule || r is ListRule);
        addError(
          attribute,
          _message(ofItems ? '${rule.name}.array' : failure, context, rule),
        );
        _failed.putIfAbsent(attribute, () => []).add(rule.name);
        // Laravel's shouldStopValidating: `bail` stops at any failure; a
        // failed rule of Laravel's $implicitRules stops too, since the other
        // rules would only describe the empty field again ("must be a
        // string" after "is required").
        if (bail || laravelImplicitRules.contains(rule.name)) {
          return true;
        }
      }
      return false;
    }

    FutureOr<void> from(int at) {
      for (var i = at; i < ruleList.length; i++) {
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
        if ((rule.name == 'unique' || rule.name == 'exists') &&
            (_errors?[attribute]?.isNotEmpty ?? false)) {
          continue;
        }
        final context = ValidationContext.at(
          path: path,
          rulePattern: patterns?[i] ?? pattern,
          value: value,
          present: present,
          data: _input,
          container: container,
          locale: locale,
          numeric: numeric,
          // Not as it was: by path.
          booleanFields: _booleans,
          attributeNames: attributes,
          memo: _memos[_errors!] ??= {},
          // Not as it was: `in` beside `array` is about each element (1.34).
          isArray: ruleList.any((r) => r is ArrayRule),
        );
        final failure = rule.passes(context);
        if (failure is Future<String?>) {
          return failure.then(
            (failure) => ends(failure, context, rule) ? null : from(i + 1),
          );
        }
        if (ends(failure, context, rule)) {
          return null;
        }
      }
      return null;
    }

    return from(0);
  }

  String _message(String key, ValidationContext context, Rule rule) {
    final ValidationContext(:attribute, :pattern) = context;
    final display = context.ownDisplayName;
    final override =
        messages['$attribute.${rule.name}'] ??
        (context.matchesRuleKey ? messages['$pattern.${rule.name}'] : null) ??
        messages[rule.name] ??
        messages[key];
    final overrides = <String, String>{key: ?override};
    return ValidationMessages.resolve(
      key,
      locale: locale,
      attribute: display,
      parameters: rule.parametersFor(context),
      overrides: overrides,
    );
  }

  /// Expands a wildcard [pattern] against [data] into concrete attributes.
  /// Patterns without `*` are returned unchanged.
  ///
  /// An empty key is a key (`{"": {"role": …}}` against `*.role` is
  /// `.role`, as Laravel's `Arr::dot` writes it, `Arr.php` 12.x :184-206),
  /// not the absence of a prefix.
  static List<String> expandPattern(Object? data, String pattern) => [
    for (final path in _expand(PathPattern.parse(pattern), data)) path.dotted,
  ];
}

PathLookup _lookup(InputPath path, Object? data) {
  Object? current = data;
  for (final segment in path.segments) {
    if (current is Map<Object?, Object?>) {
      if (!current.containsKey(segment.key)) {
        return (found: false, value: null);
      }
      current = current[segment.key];
    } else if (current is List<Object?>) {
      final index = segment.indexIn(current.length);
      if (index == null || ListWithGaps.isGap(current, index)) {
        return (found: false, value: null);
      }
      current = current[index];
    } else {
      return (found: false, value: null);
    }
  }
  return (found: true, value: current);
}

List<InputPath> _expand(PathPattern pattern, Object? data) {
  final parts = pattern.parts;
  if (!pattern.hasAsterisk) {
    return [
      InputPath([for (final part in parts) PathSegment(part ?? '*')]),
    ];
  }
  final results = <InputPath>[];
  final literal = [
    for (final part in parts) part == null ? null : PathSegment(part),
  ];
  final stack = <PathSegment>[];
  void walk(Object? current, int at) {
    if (at == parts.length) {
      results.add(InputPath(stack));
      return;
    }
    final segment = literal[at];
    if (segment == null) {
      if (current is List<Object?>) {
        for (var i = 0; i < current.length; i++) {
          stack.add(PathSegment.element(i));
          walk(current[i], at + 1);
          stack.removeLast();
        }
      } else if (current is Map<Object?, Object?>) {
        for (final key in current.keys) {
          stack.add(PathSegment('$key'));
          walk(current[key], at + 1);
          stack.removeLast();
        }
      }
      return;
    }
    final child = switch (current) {
      Map<Object?, Object?>() => current[segment.key],
      List<Object?>() => switch (segment.indexIn(current.length)) {
        final int index => current[index],
        null => null,
      },
      _ => null,
    };
    stack.add(segment);
    walk(child, at + 1);
    stack.removeLast();
  }

  walk(data, 0);
  return results;
}
