import 'dart:async';
import 'dart:collection';

import 'package:meta/meta.dart';

import '../foundation/container.dart';
import '../foundation/key_index.dart';
import 'input_path.dart';
import 'messages.dart';
import 'object_rules.dart';
import 'rule.dart';
import 'rule_parser.dart';
import 'rules.dart'
    show
        ArrayRule,
        BooleanRule,
        CompareRule,
        DateCompareRule,
        DateFormatRule,
        DecimalRule,
        ExcludeRule,
        IntegerRule,
        ListRule,
        MapRule,
        NumericRule;
import 'validated_data.dart';
import 'validated_shape.dart';
import 'validation_exception.dart';

/// Validates a map of input against rules (BLUEPRINT_V2 §7.4).
///
/// Rule keys may contain `*` wildcards (`items.*.id`); each concrete
/// attribute present in the input is validated separately and errors are
/// reported under the concrete path (`items.2.id`). `a\.b` is the key `a.b`
/// itself, not `b` below `a`, reported as `a.b`. Semantics follow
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

  /// The attributes with a `boolean` rule after `when`, `unless` and
  /// `forEach` are expanded, as Laravel's
  /// `shouldConvertToBoolean` reads `$this->rules` once they are; filled
  /// by [run].
  BooleanFields? _booleans;

  // The first format of each attribute with a `date_format` rule, where a
  // rule compares dates; set by each run.
  Map<InputPath, String> _dateFormats = const <InputPath, String>{};

  /// Custom messages keyed by `attribute.rule` or `rule`.
  final Map<String, String> messages;

  /// Display names for attributes (`email` → `email address`), by the
  /// attribute (`items.0.price`) or its rule key (`items.*.price`). An
  /// attribute without one is named by the application's translation line
  /// `validation.attributes.<attribute>` in [locale], else by itself with
  /// `_` as spaces ([ValidationContext.displayName]). An escaped dot of the
  /// rule key (`r'a\.b'`, a `Field`) may stay escaped here.
  final Map<String, String> attributes;

  // [attributes] by the names they are looked up with, where a dot is never
  // escaped. One written so already goes first.
  late final Map<String, String> _names =
      attributes.keys.any((name) => name.contains(r'\.'))
      ? {
          for (final MapEntry(:key, :value) in attributes.entries)
            PathPattern.parse(key).dotted: value,
          ...attributes,
        }
      : attributes;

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

  /// Adds a literal error message for [attribute], unless it has that one
  /// already (Laravel's `MessageBag::add`).
  void addError(String attribute, String message) {
    if (_running) {
      (_named ??= {}).add(attribute);
    }
    _addError(attribute, message);
  }

  void _addError(String attribute, String message) {
    final errors = _errors ??= {};
    final messages = errors.putIfAbsent(attribute, () => []);
    if (!messages.contains(message)) {
      messages.add(message);
      if (attribute.length > _shortText) {
        _longErrors += attribute.length + message.length - _shortText;
      }
    }
    if (errors.length > _mostUnseenNames) {
      final names = _errorNames ??= KeyIndex.of(errors.keys);
      names.add(attribute.hashCode, isNew: errors.length > names.keys);
    }
  }

  // The keys of the input are the client's, and one of them may be as long as
  // the request allows: it is in the name of every element below it, and in
  // each of their errors. So what a name of more than [_shortText] characters
  // has beyond them is counted, and the error with it, and a run ends when
  // they are too many together. Names of a usual length never come to that,
  // however many there are and however long the messages of the application.
  static const int _shortText = 256;
  static const int _mostLongErrors = 4 << 20;
  static const int _mostLongNames = 16 << 20;
  int _longErrors = 0;
  int _longNames = 0;

  // The client can also choose its keys so that the names with them want the
  // same places of a map. A run ends at them too: whoever takes the errors
  // over puts the names into another map. So many do not matter.
  static const int _mostUnseenNames = 1000;
  KeyIndex? _errorNames;

  static int _beyondShort(int length) =>
      length > _shortText ? length - _shortText : 0;

  /// Errors from the last [run] (empty when valid).
  Map<String, List<String>> get errors {
    final errors = _errors;
    return errors == null || errors.isEmpty
        ? const {}
        : Map.unmodifiable(errors);
  }

  final Map<String, List<String>> _failed = {};

  // Which attributes have an error: those whose rules gave one, by path, and
  // those that [addError] named. To ask by the name alone, that of every
  // attribute would have to be written.
  Set<InputPath> _failedAt = const {};
  Set<String>? _named;

  bool _hasFailed(InputPath path) =>
      _failedAt.contains(path) || (_named?.contains(path.dotted) ?? false);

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

  // Whether every rule of the last run was asked, or left out since one before
  // it failed, and no hook threw: else nothing is known about the input.
  bool _checked = false;

  /// Runs validation and returns the errors (empty when valid).
  ///
  /// The answer is held by this validator ([errors], [failed],
  /// [validated]), so a run begun while another is under way is a
  /// [StateError]: make a validator for each.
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
    if (_running) {
      throw StateError(
        'This validator is still running. Its errors and validated data are '
        'those of one run: await it first, or make another Validator.',
      );
    }
    _running = true;
    _checked = false;
    var waits = false;
    try {
      _errors = null;
      _errorNames = null;
      _longErrors = _longNames = 0;
      _failed.clear();
      _failedAt = const {};
      _named = null;
      _excluded = const {};
      _nestedPatterns = const {};
      _parents = const {};
      _unnamed = const {};
      _input = _left = data;
      _own = const {};
      _maps = InputMaps();
      _memo = {};
      final plan = _planned();
      final waiting = _next(plan);
      waits = waiting is Future<void> || _after.isNotEmpty;
      _checked = !waits;
      return waits ? _finish(plan, waiting) : null;
    } finally {
      // Else [_finish] ends it, which it may have by now.
      if (!waits) {
        _running = false;
      }
    }
  }

  /// The attributes to validate, in order, each with its rules.
  _Plan _planned() {
    var expanding = false;
    var boolean = false;
    var compared = false;
    for (final list in rules.values) {
      for (var i = 0; i < list.length; i++) {
        final rule = list[i];
        expanding = expanding || rule is ExpandingRule;
        boolean = boolean || rule is BooleanRule;
        compared = compared || rule is DateCompareRule;
      }
    }
    final plan = _Plan();
    // Laravel's filterConditionalRules: `when`/`unless` are decided once,
    // on the whole input, before any rule runs.
    final resolved = _resolved = !expanding
        ? rules
        : {
            for (final MapEntry(:key, :value) in rules.entries)
              key: _resolveConditionals(value, key),
          };
    // Laravel's explodeWildcardRules: every `forEach` is compiled before
    // any rule runs, so a dependent rule (`required_if:flag,true`) sees a
    // `boolean` rule whichever `when` or `forEach` gave it.
    final patterns = <PathPattern>[];
    for (final MapEntry(:key, value: list) in resolved.entries) {
      final pattern = PathPattern.ofRule(key);
      patterns.add(pattern);
      if (!expanding && !pattern.hasAsterisk) {
        plan.attributes.add(_Planned(pattern.own, pattern, list));
        continue;
      }
      for (final path in _attributes(pattern)) {
        _plan(path, pattern, list, plan.attributes);
      }
      if (_longNames > _mostLongNames) {
        // `forEach` is given the name of each element.
        addError(key, 'The names of these fields are too long.');
        return _Plan();
      }
    }
    if (_unnamed.isNotEmpty) {
      _unnamed.removeAll([for (final planned in plan.attributes) planned.path]);
    }
    if (_nestedPatterns.isNotEmpty || _anyMeet(patterns)) {
      plan.attributes = _merged(plan.attributes);
    }
    _booleans = !expanding && !boolean
        ? null
        : BooleanFields({
            for (final _Planned(:path, :rules) in plan.attributes)
              // Laravel's shouldConvertToBoolean compares the whole rule string
              // with `boolean`, so a `boolean:strict` field is not one.
              if (_hasBoolean(rules)) path,
          });
    _dateFormats = !expanding && !compared
        ? const {}
        : {
            for (final _Planned(:path, :rules) in plan.attributes)
              if (rules.whereType<DateFormatRule>().firstOrNull
                  case final rule?)
                path: rule.formats.first,
          };
    return plan;
  }

  /// Validates the attributes of [plan] that are left, up to the first that
  /// gives a future. [_stops] is asked after each, never in front of the
  /// first: a `when` or `forEach` callback can have added an error already.
  FutureOr<void> _next(_Plan plan) {
    final attributes = plan.attributes;
    while (plan.next < attributes.length) {
      final planned = attributes[plan.next++];
      if (_isExcluded(planned.path)) {
        continue;
      }
      final waiting = _validateAttribute(planned);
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
    try {
      while (waiting is Future<void>) {
        await waiting;
        waiting = _stops ? null : _next(plan);
      }
      _checked = true;
      for (final hook in _after) {
        await hook(this);
      }
    } on Object {
      _checked = false; // A hook that threw may have been to refuse it.
      rethrow;
    } finally {
      _running = false;
    }
  }

  /// Whether the attributes that are left are not validated any more: after
  /// the first that failed, if so asked, or once the errors are as long as
  /// they may be or their names collide.
  bool get _stops =>
      _longErrors > _mostLongErrors ||
      (_errorNames?.isCrowded ?? false) ||
      stopOnFirstFailure && (_errors?.isNotEmpty ?? false);

  /// Whether every rule passes.
  Future<bool> passes() async => (await run()).isEmpty;

  /// Whether any rule fails.
  Future<bool> fails() async => !(await passes());

  /// Runs validation and throws [ValidationException] on failure; returns
  /// only the validated attributes otherwise.
  Future<ValidatedData> validate() async => validateNow();

  /// [validate], at once when no rule gives a future and there is no hook.
  /// The data is read as soon as the run ends: the next one may begin before
  /// the caller goes on.
  @internal
  FutureOr<ValidatedData> validateNow() {
    final waiting = _run();
    return waiting is Future<void>
        ? waiting.then((_) => validated())
        : validated();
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
  ///
  /// After a run with [errors] it throws them as a [ValidationException], as
  /// in Laravel. Before the rules of a run are through, and after one that
  /// threw, it is a [StateError]: Laravel runs the rules then, which may have
  /// to wait here, so [validate] does it. An [after] hook runs behind the
  /// rules and may call it, but what it gets there is not final: that hook or
  /// a later one can still refuse the input with [addError].
  ValidatedData validated() {
    if (!_checked) {
      throw StateError(
        'Nothing is validated: no run of this validator has ended, or the '
        'last one threw. Await validate(), or run() before validated().',
      );
    }
    final errors = _errors;
    if (errors != null && errors.isNotEmpty) {
      throw ValidationException(errors);
    }
    return named();
  }

  /// What the rules name, whether they passed or not: [validated] once they
  /// have.
  @internal
  ValidatedData named() {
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
            path.parent.lookup(input, _maps).value is ListWithGaps,
      );
    }
    for (final MapEntry(:key, value: list) in resolved.entries) {
      shape.add(
        PathPattern.ofRule(key),
        parent: list.any(_namesChildren),
        leavesOut: list.any(_leavesOut),
      );
    }
    for (final pattern in _nestedPatterns) {
      shape.add(pattern);
    }
    return ValidatedData(shape.of(input));
  }

  /// Whether [rule] leaves its attribute out of every run it does not fail.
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
  List<InputPath> _attributes(PathPattern pattern) =>
      pattern.expand(_input, _maps);

  /// [data] without the excluded attributes, as Laravel's `removeAttribute`:
  /// a later rule sees them as missing. [data] itself stays as given.
  late Map<String, Object?> _input = data;

  /// What [_input] shows, and the maps and lists of it that [_without] has made
  /// in this run. It changes them in place: a list of which each element loses
  /// a field would be copied for each of them otherwise.
  late Map<String, Object?> _left = data;
  Set<Object> _own = const {};

  // To follow a path through [_input]: one per run.
  InputMaps _maps = InputMaps();

  // ValidationContext.memo, one per run.
  Map<Object, Object?> _memo = const {};

  // These four are empty for most rules, and then one set for all: whoever
  // puts something in makes one ([_with]).
  Set<InputPath> _excluded = const {};

  /// The attributes `forEachNested` gave rules in the last [run]
  /// (`items.2.meta`); [validated] includes them, as Laravel merges
  /// compiled rules into the validator's rules.
  Set<PathPattern> _nestedPatterns = const {};

  /// The rules of the last [run], `when` and `unless` decided.
  Map<String, List<Rule>>? _resolved;

  /// The attributes a `forEach` of the last [run] gave a rule that
  /// [_namesChildren].
  Set<InputPath> _parents = const {};

  /// The attributes that got rules for their keys from a `forEachNested` of
  /// the last [run], and none of their own.
  Set<InputPath> _unnamed = const {};

  static Set<T> _with<T>(Set<T> set, T one) =>
      (set.isEmpty ? <T>{} : set)..add(one);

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
      if (depth > 0 && list.any(_namesChildren)) {
        _parents = _with(_parents, path);
      }
      plan.add(_Planned(path, pattern, list));
      return;
    }
    _checkNesting(depth, pattern.written);
    if (_longNames > _mostLongNames) {
      return;
    }
    final attribute = path.dotted;
    _longNames += _beyondShort(attribute.length);
    final ForEachItem item = (
      value: path.lookup(_input, _maps).value,
      attribute: attribute,
      parent: path.length == 1 ? null : path.parent.lookup(_input, _maps).value,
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
    // Each of them is written with the name of the element before it.
    _longNames += _beyondShort(attribute.length) * nested.length;
    if (own.isEmpty && nested.isNotEmpty) {
      _unnamed = _with(_unnamed, path);
    } else {
      _plan(path, pattern, own, plan, depth + 1);
    }
    for (final MapEntry(:key, value: rules) in nested.entries) {
      final below = PathPattern.exact(path).append(key);
      _nestedPatterns = _with(_nestedPatterns, below);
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
          : _Planned(
              first.path,
              first.pattern,
              [...first.rules, ...next.rules],
              [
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
    _excluded = _with(_excluded, path);
    if (!_maps.of(_left).containsKey(path.segments.first.key)) {
      return;
    }
    if (_own.isEmpty) {
      _own = Set.identity();
    }
    final was = path.lookup(_left, _maps);
    _left = _without(_left, path, 0) as Map<String, Object?>;
    // An object of its own each time: a rule keeps what it has worked out for
    // an input under that input ([ValidationContext.memo]).
    _input = _maps.view(_left);
    ((_memo[LeftOut] ??= LeftOut()) as LeftOut).note(path, was, _input, _maps);
  }

  /// Copies [source] along [path] from its segment [at] on, so nothing the
  /// caller holds changes. An element of a list leaves a gap, or the
  /// indexes after it would shift.
  ///
  /// A map that code made (`FormRequest.prepare`) may have keys of any type.
  Object? _without(Object? source, InputPath path, int at) {
    final segment = path.segments[at];
    final last = at == path.length - 1;
    if (source is Map<Object?, Object?> && source.containsKey(segment.key)) {
      final own = _own.contains(source) ? source : _maps.copy(source);
      _own.add(own);
      if (last) {
        own.remove(segment.key);
      } else {
        own[segment.key] = _without(own[segment.key], path, at + 1);
      }
      return own;
    }
    if (source is List<Object?>) {
      final index = segment.indexIn(source.length);
      if (index != null && last) {
        final left = ListWithGaps.at(source, index);
        // It has the elements of [source], whoever they belong to.
        if (_own.remove(source)) {
          _own.add(left);
        }
        return left;
      }
      if (index != null) {
        final own = _own.contains(source) ? source : ListWithGaps.copy(source);
        _own.add(own);
        own[index] = _without(own[index], path, at + 1);
        return own;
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

  /// Runs the rules of [planned] on its attribute: a future only when one
  /// of them gives one.
  FutureOr<void> _validateAttribute(_Planned planned) {
    final _Planned(:path, rules: ruleList) = planned;
    final (found: present, :value) = path.lookup(_input, _maps);
    var nullable = false;
    var sometimes = false;
    var bail = false;
    // Laravel's hasRule($attribute, $this->numericRules): size rules then
    // measure a string by its numeric value.
    var numeric = false;
    var isArray = false;
    for (var i = 0; i < ruleList.length; i++) {
      final rule = ruleList[i];
      nullable = nullable || rule is NullableRule;
      sometimes = sometimes || rule is SometimesRule;
      bail = bail || rule is BailRule;
      numeric =
          numeric ||
          rule is NumericRule ||
          rule is IntegerRule ||
          rule is DecimalRule;
      isArray = isArray || rule is ArrayRule;
    }

    if (sometimes && !present) {
      return null;
    }
    // Nothing in it changes while the rules of one attribute run: the only
    // one that changes the input (`exclude`) ends them.
    final context = _context(
      path,
      planned.pattern,
      value,
      present: present,
      numeric: numeric,
      isArray: isArray,
    );
    return _runRules(planned, 0, context, nullable: nullable, bail: bail);
  }

  ValidationContext _context(
    InputPath path,
    PathPattern pattern,
    Object? value, {
    required bool present,
    required bool numeric,
    required bool isArray,
  }) => ValidationContext.at(
    path: path,
    rulePattern: pattern,
    value: value,
    present: present,
    data: _input,
    maps: _maps,
    container: container,
    locale: locale,
    numeric: numeric,
    booleanFields: _booleans,
    attributeNames: _names,
    memo: _memo,
    isArray: isArray,
    dateFormats: _dateFormats,
  );

  /// Runs the rules of [planned] from the one at [from] on.
  FutureOr<void> _runRules(
    _Planned planned,
    int from,
    ValidationContext context, {
    required bool nullable,
    required bool bail,
  }) {
    final _Planned(:path, rules: ruleList, :patterns) = planned;
    final ValidationContext(:present, :value, :numeric) = context;
    final isEmptyString = value is String && isBlank(value);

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
          _hasFailed(path)) {
        continue;
      }
      if (patterns != null && !identical(patterns[i], context.rulePattern)) {
        // A rule of another key that names this attribute too.
        context = _context(
          path,
          patterns[i],
          value,
          present: present,
          numeric: numeric,
          isArray: context.isArray,
        );
      }
      final failure = rule.passes(context);
      if (failure == null) {
        continue;
      }
      if (failure is Future<String?>) {
        return _runRest(
          failure,
          planned,
          i,
          context,
          nullable: nullable,
          bail: bail,
        );
      }
      if (_ends(failure, rule, planned, context, bail: bail)) {
        return null;
      }
    }
    return null;
  }

  // The rules from the one at [at] on, which gave [failure]. Its closure is
  // not in the loop of [_runRules], where each rule would pay for it.
  Future<void> _runRest(
    Future<String?> failure,
    _Planned planned,
    int at,
    ValidationContext context, {
    required bool nullable,
    required bool bail,
  }) {
    final rule = planned.rules[at];
    return failure.then(
      (failure) => _ends(failure, rule, planned, context, bail: bail)
          ? null
          : _runRules(planned, at + 1, context, nullable: nullable, bail: bail),
    );
  }

  /// Notes the [failure] of [rule], if it failed, and whether the rules
  /// after it are left out.
  bool _ends(
    String? failure,
    Rule rule,
    _Planned planned,
    ValidationContext context, {
    required bool bail,
  }) {
    if (failure == null) {
      return false;
    }
    final path = planned.path;
    if (ExcludeRule.names.contains(rule.name)) {
      _exclude(path);
      return true;
    }
    final attribute = context.attribute;
    _failedAt = _with(_failedAt, path);
    final key = _ofItems(failure, rule, planned.rules, context);
    _addError(attribute, _message(key, context, rule));
    _failed.putIfAbsent(attribute, () => []).add(rule.name);
    // Laravel's shouldStopValidating: `bail` stops at any failure; a
    // failed rule of Laravel's $implicitRules stops too, since the other
    // rules would only describe the empty field again ("must be a
    // string" after "is required").
    return bail || laravelImplicitRules.contains(rule.name);
  }

  static const _sizes = {
    'min', 'max', 'between', 'size', 'gt', 'gte', 'lt', 'lte', //
  };

  /// The message of [rule] that [failure] names, which beside `array` or
  /// `list` is the one for items, whatever was sent: Laravel's
  /// `getAttributeType` (`FormatsMessages.php` 12.x :226-238) asks the rules.
  /// `gt` and the like make a rule of numbers of themselves when they compare
  /// a number (`shouldBeNumeric`), and keep the message for it.
  static String _ofItems(
    String failure,
    Rule rule,
    List<Rule> rules,
    ValidationContext context,
  ) =>
      !context.numeric &&
          _sizes.contains(rule.name) &&
          failure.startsWith('${rule.name}.') &&
          !(rule is CompareRule && failure.endsWith('.numeric')) &&
          rules.any((rule) => rule is ArrayRule || rule is ListRule)
      ? '${rule.name}.array'
      : failure;

  String _message(String key, ValidationContext context, Rule rule) {
    final ValidationContext(:attribute, :rulePattern) = context;
    final display = context.ownDisplayName;
    final override = messages.isEmpty
        ? null
        : messages['$attribute.${rule.name}'] ??
              (context.matchesRuleKey
                  ? messages['${rulePattern.dotted}.${rule.name}']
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
  _Planned(this.path, this.pattern, this.rules, [this.patterns]);

  final InputPath path;
  final PathPattern pattern;
  final List<Rule> rules;

  /// The key each of [rules] was written under where they come from several;
  /// null when all are from [pattern].
  final List<PathPattern>? patterns;
}

/// The attributes of one run and how far it is.
final class _Plan {
  List<_Planned> attributes = [];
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
