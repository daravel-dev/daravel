import 'dart:math' show max;

import 'input_path.dart';
import 'object_rules.dart';
import 'php_compare.dart';
import 'rule.dart';
import 'rule_parser.dart';
import 'rules.dart';

/// Converts validation rules (the map given to `request.validate` or a
/// `FormRequest`) into a JSON Schema object (OpenAPI 3.1 dialect), so API
/// documents and generated clients describe exactly what the server
/// validates:
///
/// ```dart
/// rulesToJsonSchema({
///   'email': 'required|email|max:255',
///   'tags.*': 'string',
///   'address.city': 'nullable|string',
/// });
/// ```
///
/// Dotted keys become nested objects and `*` becomes array `items`, or the
/// `additionalProperties` of an object where the field has the rule `map` or
/// a named key beside the `*`. Indexes (`point.0`) may be of either.
/// `required`, `present`, `accepted` and `declined` (without `sometimes`)
/// list the field as required, and so does a required field below it:
/// without `address`, the server refuses the missing `address.city`.
/// `nullable` adds `"null"` to its type and to the values of `in`, unless
/// another rule refuses null anyway (`required|nullable`),
/// `min`/`max`/`between`/`size` map to the length, value or item bounds of the
/// field's type, and `confirmed` adds the `<field>_confirmation` property, or
/// the one it names (`confirmed:repeat`).
///
/// A field that only some requests need (`required_if`, `exclude_if` before
/// `required`, a rule in [Rules.when]) is optional here, and its
/// `description` names the condition. What a [Rules.forEach] callback returns
/// is not seen.
Map<String, Object?> rulesToJsonSchema(Map<String, Object> rules) {
  final root = _Node();
  final confirming = <(_Node, String)>[];
  var order = 0;
  for (final MapEntry(key: path, value: parsed) in RuleParser.parseMap(
    rules,
  ).entries) {
    final node = root.at(path)
      ..order = order++
      ..rules.addAll(parsed);
    for (final rule in parsed.whereType<ConfirmedRule>()) {
      if (rule.field case final field?) {
        confirming.add((node, field));
      } else if (!identical(node.parent?.items, node)) {
        // Made at once, to stand behind its field in the document.
        root.at('${path}_confirmation').confirms.add(node);
      }
    }
  }
  for (final (node, field) in confirming) {
    root.at(field).confirms.add(node);
  }
  return root.toSchema(isRoot: true);
}

const Set<String> _boundKeys = {'minimum', 'maximum', 'minLength', 'maxLength'};

final class _Node {
  _Node([this.parent, this.path = '']);

  final _Node? parent;

  /// The key as written, for the descriptions.
  final String path;
  final Map<String, _Node> children = <String, _Node>{};
  final List<Rule> rules = <Rule>[];
  _Node? items;

  /// The fields that this one has to repeat (`confirmed`).
  final Set<_Node> confirms = {};

  /// Whether no rule names this field or one below it.
  bool get _isBare => rules.isEmpty && children.isEmpty && items == null;

  /// The field of a rule key, by its [key] from here; made when it is new.
  _Node at(String key) {
    var node = this;
    for (final part in PathPattern.parse(key).parts) {
      final parent = node;
      final path = [
        if (parent.path.isNotEmpty) parent.path,
        part?.replaceAll('.', r'\.') ?? '*',
      ].join('.');
      node = part == null
          ? (parent.items ??= _Node(parent, path))
          : parent.children.putIfAbsent(part, () => _Node(parent, path));
    }
    return node;
  }

  /// The element of a list that holds this field, the innermost; the root
  /// where none does.
  _Node get _element {
    var node = this;
    while (node.parent != null && !identical(node.parent!.items, node)) {
      node = node.parent!;
    }
    return node;
  }

  bool _isBelow(_Node above) =>
      identical(this, above) || (parent?._isBelow(above) ?? false);

  /// Whether each input has to repeat [of] here: it asks for that field, by a
  /// rule that no exclude rule lifts, and wherever it does it holds this one.
  bool _repeats(_Node of) =>
      of.rules.any(_requires) &&
      !of.rules.any(_canBe<SometimesRule>) &&
      !of.rules.any(_canBe<ExcludeRule>) &&
      of._excludedAbove(of.order).isEmpty &&
      _isBelow(of._element);

  /// The place of the key among the rules: the validator goes through them
  /// in this order, and an exclude rule only stops what comes later.
  int order = 0;

  /// The keys that ask for this field, by their [order]: its own, and those
  /// of the named fields below it. The validator looks for `address.city`
  /// whether `address` was sent, is null or has the rule `sometimes`; what
  /// `*` stands for it only looks for in the elements there are
  /// ([PathPattern.expand]).
  late final List<int> _demands = _demandsWithout(path);

  /// The [_demands] of an input without the field [gone], which is this one
  /// or one above it, or with null there ([goneIsNull]).
  List<int> _demandsWithout(String gone, {bool goneIsNull = false}) => [
    if (rules.any(_requires) && !rules.any(_canBe<SometimesRule>)) order,
    for (final of in confirms)
      if (_repeats(of) && of._isNeverNull) of.order,
    ..._demandsBelowWithout(gone, goneIsNull: goneIsNull),
  ];

  List<int> _demandsBelowWithout(String gone, {bool goneIsNull = false}) => [
    for (final child in children.values)
      for (final demand in child._demandsWithout(gone, goneIsNull: goneIsNull))
        if (!child._excludes(
          demand,
          missing: true,
          gone: gone,
          goneIsNull: goneIsNull,
        ))
          demand,
  ];

  /// Whether some input excludes this field before [demand] is read. When it
  /// is [missing], `sometimes` ends its rules before an exclude rule runs.
  /// The field [gone] is missing or, with [goneIsNull], null, and what is
  /// below it is missing.
  bool _excludes(
    int demand, {
    required bool missing,
    String? gone,
    bool goneIsNull = false,
  }) {
    if (missing && rules.any((rule) => rule is SometimesRule)) {
      return false;
    }
    bool excludes(Rule rule) => _canExclude(rule, gone, isNull: goneIsNull);
    return demand == order
        ? rules
              .takeWhile((rule) => !(missing ? _requires : _refusesNull)(rule))
              .any(excludes)
        : demand > order && rules.any(excludes);
  }

  /// Whether [rule] can exclude its field without the field [gone]:
  /// `exclude_if` and `exclude_with` do nothing when the field that they
  /// look at is missing.
  static bool _canExclude(Rule rule, String? gone, {required bool isNull}) {
    bool can(Rule rule) => _canExclude(rule, gone, isNull: isNull);
    return switch (rule) {
      ConditionalRule(:final rules, :final otherwise) =>
        rules.any(can) || otherwise.any(can),
      ExcludeRule(
        name: 'exclude_if' || 'exclude_with',
        :final other?,
        :final values,
      )
          when gone != null && (other == gone || other.startsWith('$gone.')) =>
        // A null field is there: `exclude_with` sees it, `exclude_if` when
        // null is one of its values.
        isNull &&
            other == gone &&
            (rule.name == 'exclude_with' ||
                values.any((value) => value.toLowerCase() == 'null')),
      _ => rule is ExcludeRule,
    };
  }

  /// The fields above this one that some input excludes, and this one with
  /// them, before [demand] is read.
  Iterable<_Node> _excludedAbove(
    int demand, {
    String? gone,
    bool goneIsNull = false,
  }) sync* {
    if (parent case final parent?) {
      yield* parent._excludedAbove(demand, gone: gone, goneIsNull: goneIsNull);
      if (parent._excludes(
        demand,
        missing: false,
        gone: gone,
        goneIsNull: goneIsNull,
      )) {
        yield parent;
      }
    }
  }

  /// Whether the validator refuses every input without this field. What it
  /// refuses under a condition only is optional, and [_conditions] says when.
  late final bool required = _demands.any(
    (demand) =>
        !_excludes(demand, missing: true, gone: path) &&
        _excludedAbove(demand, gone: path).isEmpty,
  );

  /// Whether null is refused although the rules say `nullable`, which only
  /// skips the rules that are not implicit.
  bool get _neverNull =>
      [
        if (rules.any(_refusesNull)) order,
        ..._demandsBelowWithout(path, goneIsNull: true),
      ].any(
        (demand) =>
            !_excludes(demand, missing: false, gone: path, goneIsNull: true) &&
            _excludedAbove(demand, gone: path, goneIsNull: true).isEmpty,
      );

  bool get _takesNull => !_neverNull && rules.any(_canBe<NullableRule>);

  /// Whether the rules of this field alone refuse null: one such as
  /// `required`, or its type without `nullable`. A field that is null needs no
  /// other to repeat it: a missing one is null as well.
  bool get _isNeverNull =>
      rules.any(_refusesNull) ||
      !rules.any(_canBe<NullableRule>) &&
          rules.any(
            (rule) => rule is ArrayRule || rule.schemaHint.containsKey('type'),
          );

  /// Whether null is refused here for a field that is always sent.
  bool get _repeatsNoNull =>
      confirms.any((of) => _repeats(of) && of._isNeverNull);

  /// The schema of a field without rules of its own, by those it repeats.
  /// Its type is that of the fields that are always sent, where one is.
  Map<String, Object?> _repeating() {
    final always = confirms.where(_repeats);
    final types = always.isEmpty
        ? {for (final of in confirms) of.typeName}
        : {for (final of in always) ?of.typeName};
    final type = [
      if (always.isNotEmpty || types.length == 1) ...types.nonNulls,
    ];
    final takesNull = !_repeatsNoNull && confirms.any((of) => of._takesNull);
    return <String, Object?>{
      if (type.length == 1 && !takesNull)
        'type': type.single
      else if (type.isNotEmpty)
        'type': [...type, if (takesNull) 'null']
      else if (takesNull)
        'nullable': true,
      'description':
          'Must match ${_all([for (final of in confirms) of.path])}.',
    };
  }

  static bool _refusesNull(Rule rule) => switch (rule) {
    RequiredRule() || FilledRule() => true,
    AcceptanceRule(:final other) => other == null,
    _ => false,
  };

  static bool _requires(Rule rule) =>
      rule.implicit && rule.schemaHint['required'] == true;

  /// Whether [rule] is a [T], or one under some condition.
  static bool _canBe<T extends Rule>(Rule rule) => switch (rule) {
    ConditionalRule(:final rules, :final otherwise) =>
      rules.any(_canBe<T>) || otherwise.any(_canBe<T>),
    _ => rule is T,
  };

  /// When a field that the schema calls optional is required or ignored, in
  /// sentences: a JSON Schema of single fields has no keyword for it.
  List<String> get _conditions {
    final ignored = rules.map(_ignoredWhen).nonNulls.toList();
    final above = {
      for (final demand in _demands) ..._excludedAbove(demand, gone: path),
    };
    return [
      ...ignored,
      if (required || ignored.contains('Ignored.'))
        ...const <String>[]
      else if (_demands.any(
        (demand) => _excludes(demand, missing: true, gone: path),
      ))
        'Required otherwise.'
      else if (_demands.isNotEmpty)
        'Required, unless ${_or(above.map((node) => node.path))} is ignored.'
      else if (rules.any((rule) => rule is SometimesRule))
        ...const <String>[]
      else if (rules.any(_requires))
        'Required, unless a condition that only the server knows holds.'
      else
        ...rules.map(_requiredWhen).nonNulls,
    ];
  }

  static const _server = 'under a condition that only the server knows';

  static String? _ignoredWhen(Rule rule) => switch (rule) {
    ExcludeRule(:final name, :final other?, :final values) => switch (name) {
      'exclude_if' => 'Ignored when ${_is(other, values)}.',
      'exclude_unless' => 'Ignored unless ${_is(other, values)}.',
      'exclude_with' => 'Ignored when `$other` is sent.',
      _ => 'Ignored when ${_or([other, ...values])} is empty.',
    },
    ExcludeRule() => 'Ignored.',
    ConditionalRule() when _canBe<ExcludeRule>(rule) => 'Ignored $_server.',
    _ => null,
  };

  static String? _requiredWhen(Rule rule) => switch (rule) {
    RequiredIfRule(:final other, :final values) ||
    DependentRule(
      name: 'present_if',
      :final other,
      :final values,
    ) => 'Required when ${_is(other, values)}.',
    RequiredUnlessRule(:final other, :final values) ||
    DependentRule(
      name: 'present_unless',
      :final other,
      :final values,
    ) => 'Required unless ${_is(other, values)}.',
    RequiredWithRule(:final others) =>
      'Required when ${_or(others)} is not empty.',
    RequiredWithAllRule(:final others) =>
      'Required when ${_and(others)} not empty.',
    RequiredWithoutRule(:final others) =>
      'Required when ${_or(others)} is empty.',
    RequiredWithoutAllRule(:final others) =>
      'Required when ${_and(others)} empty.',
    PresenceWithRule(name: 'present_with', :final others) =>
      'Required when ${_or(others)} is sent.',
    PresenceWithRule(name: 'present_with_all', :final others) =>
      'Required when ${_and(others)} sent.',
    RequiredIfAcceptedRule(:final other) =>
      'Required when `$other` is accepted.',
    AcceptanceConditionRule(name: 'required_if_declined', :final other) =>
      'Required when `$other` is declined.',
    AcceptanceRule(:final name, :final other?, :final values) =>
      'Must be ${name.split('_').first} when ${_is(other, values)}.',
    ConditionalRule(:final rules, :final otherwise)
        when [
          ...rules,
          ...otherwise,
        ].any((rule) => _requires(rule) || _requiredWhen(rule) != null) =>
      'Required $_server.',
    _ => null,
  };

  static String _or(Iterable<String> names) =>
      names.map((name) => '`$name`').join(' or ');

  static String _all(List<String> names) =>
      names.map((name) => '`$name`').join(' and ');

  static String _and(List<String> names) =>
      '${_all(names)} ${names.length == 1 ? 'is' : 'are'}';

  static String _is(String other, List<String> values) =>
      '`$other` is ${_or(values)}';

  Map<String, Object?> toSchema({bool isRoot = false}) {
    if (confirms.isNotEmpty && _isBare) {
      return _repeating();
    }
    final schema = <String, Object?>{};
    final isArray = rules.any((r) => r is ArrayRule);
    List<Object?>? elements;
    for (final rule in rules) {
      if (rule is InRule && isArray && !rule.negate) {
        // With `array` beside it, `in` is about each element.
        elements = rule.values;
        continue;
      }
      // Size rules hint every bound; the type decides which one applies.
      final sized =
          rule is MinRule ||
          rule is MaxRule ||
          rule is BetweenRule ||
          rule is SizeRule;
      for (final MapEntry(:key, :value) in rule.schemaHint.entries) {
        if (key == 'required' || (sized && _boundKeys.contains(key))) {
          continue; // Handled below, depending on the type.
        }
        schema[key] = switch (key) {
          'type' => typeName,
          'enum' when rule is InRule => _ofType(rule.values, typeName),
          _ => value,
        };
      }
    }
    if (children.isNotEmpty || isRoot) {
      schema['type'] = isRoot || _isObject
          ? 'object'
          : (schema['type'] == 'array' ? 'array' : ['array', 'object']);
      final properties = <String, Object?>{};
      final required = <String>[];
      for (final MapEntry(key: name, value: child) in children.entries) {
        properties[name] = child.toSchema();
        if (child.required) {
          required.add(name);
        }
      }
      schema['properties'] = properties;
      if (required.isNotEmpty) {
        schema['required'] = required;
      }
    }
    final itemNode = items;
    if (itemNode != null && _isObject) {
      schema['additionalProperties'] = itemNode.toSchema();
    } else if (itemNode != null) {
      schema['type'] = 'array';
      schema['items'] = itemNode.toSchema();
    }
    if (schema['type'] == null && isArray) {
      // Laravel's `array` is a JSON array or object.
      schema['type'] = ['array', 'object'];
    }
    if (elements != null) {
      for (final each in [
        if (schema['type'] != 'object') 'items',
        if (schema['type'] is List) 'additionalProperties',
      ]) {
        final own = schema[each] as Map<String, Object?>?;
        final listed = _ofType(elements, switch (own?['type']) {
          [final Object? type, ...] => type,
          final type => type,
        });
        schema[each] = <String, Object?>{
          ...?own,
          'enum': switch (own?['enum']) {
            final List<Object?> both => listed.where(both.contains).toList(),
            _ => listed,
          },
        };
      }
    }
    _applyBounds(schema);
    if (_takesNull && !_repeatsNoNull) {
      final type = schema['type'];
      if (type is List<Object?>) {
        schema['type'] = [...type, 'null'];
      } else if (type is String) {
        schema['type'] = [type, 'null'];
      } else if (type == null) {
        schema['nullable'] = true;
      }
      // `in` does not run on null, and a schema asks both.
      if (schema['enum'] case final List<Object?> values
          when !values.contains(null)) {
        schema['enum'] = [...values, null];
      }
    }
    final description = [?schema['description'], ..._conditions].join(' ');
    if (description.isNotEmpty) {
      schema['description'] = description;
    }
    return schema;
  }

  /// The [values] of `in` as a field of [type] has them in JSON, without
  /// those that none has: `in` compares texts, so `01` is not the integer 1.
  static List<Object?> _ofType(List<Object?> values, Object? type) {
    final typed = {
      for (final value in values)
        ...switch (type) {
          'string' => ['$value'],
          'integer' || 'number' => switch (NumericRule.asNum(value)) {
            final number?
                when '$number' == '$value' &&
                    (number is int || type == 'number') =>
              [number],
            _ => const <Object?>[],
          },
          'boolean' => switch (phpStringForm(value)) {
            '1' || 'true' => [true],
            '' || 'false' => [false],
            _ => const <Object?>[],
          },
          _ => [value],
        },
    };
    return typed.isEmpty ? values : typed.toList();
  }

  /// The schema type implied by the rules alone (before bounds/nullable). A
  /// rule for texts beside `numeric` or `integer` wants the text of a number;
  /// `date_format` takes a number too.
  String? get typeName {
    String? type;
    for (final rule in rules) {
      switch (rule.schemaHint['type']) {
        case 'string' when rule is DateFormatRule:
          type ??= 'string';
        case 'string':
          return 'string';
        case final String other:
          type = other;
      }
    }
    return type ?? (_isObject ? 'object' : (items != null ? 'array' : null));
  }

  /// Whether what is named below is in an object. The indexes of a list are
  /// names as well (`point.0`), of an object or a list.
  bool get _isObject =>
      children.keys.any((name) => !_index.hasMatch(name)) ||
      rules.any((rule) => rule is MapRule);

  static final _index = RegExp(r'^\d+$');

  void _applyBounds(Map<String, Object?> schema) {
    if (schema['format'] == 'binary') {
      // File sizes are kilobytes, not string lengths.
      final limits = [
        for (final rule in rules)
          switch (rule) {
            MinRule(:final min) => 'at least $min KB',
            MaxRule(:final max) => 'at most $max KB',
            BetweenRule(:final min, :final max) => '$min to $max KB',
            SizeRule(:final size) => 'exactly $size KB',
            _ => null,
          },
      ].nonNulls;
      if (limits.isNotEmpty) {
        schema['description'] = 'File size: ${limits.join(', ')}.';
      }
      return;
    }
    final type = schema['type'];
    final (minKey, maxKey) = switch (type) {
      // The bounds are of the number that the text is.
      'string'
          when rules.any(
            (r) => r is NumericRule || r is IntegerRule || r is DecimalRule,
          ) =>
        (null, null),
      'string' => ('minLength', 'maxLength'),
      'array' => ('minItems', 'maxItems'),
      'integer' || 'number' => ('minimum', 'maximum'),
      _ => (null, null),
    };
    if (minKey == null || maxKey == null) {
      return; // Laravel's size rules depend on the type; unknown here.
    }
    // A length is a whole number, not below zero; the server takes any bound.
    final isLength = type == 'string' || type == 'array';
    num low(num bound) => isLength ? max(bound.ceil(), 0) : bound;
    num high(num bound) => isLength ? max(bound.floor(), 0) : bound;
    for (final rule in rules) {
      switch (rule) {
        case MinRule(:final min):
          schema[minKey] = low(min);
        case MaxRule(:final max):
          schema[maxKey] = high(max);
        case BetweenRule(:final min, :final max):
          schema[minKey] = low(min);
          schema[maxKey] = high(max);
        case SizeRule(:final size):
          schema[minKey] = low(size);
          schema[maxKey] = high(size);
        default:
          break;
      }
    }
  }
}
