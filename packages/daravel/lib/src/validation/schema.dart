import 'input_path.dart';
import 'object_rules.dart';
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
/// Dotted keys become nested objects and `*` becomes array `items`.
/// `required`, `present`, `accepted` and `declined` (without `sometimes`)
/// list the field as required, and so does a required field below it:
/// without `address`, the server refuses the missing `address.city`.
/// `nullable` adds `"null"` to its type, unless another rule refuses null
/// anyway (`required|nullable`), `min`/`max`/`between`/`size` map to
/// the length, value or item bounds of the field's type, and `confirmed`
/// adds the `<field>_confirmation` property.
Map<String, Object?> rulesToJsonSchema(Map<String, Object> rules) {
  final root = _Node();
  for (final MapEntry(key: path, value: parsed) in RuleParser.parseMap(
    rules,
  ).entries) {
    var node = root;
    for (final part in PathPattern.parse(path).parts) {
      final parent = node;
      node = part == null
          ? (parent.items ??= _Node(parent))
          : parent.children.putIfAbsent(part, () => _Node(parent));
    }
    node.rules.addAll(parsed);
  }
  return root.toSchema(isRoot: true);
}

const Set<String> _boundKeys = {'minimum', 'maximum', 'minLength', 'maxLength'};

final class _Node {
  _Node([this.parent]);

  final _Node? parent;
  final Map<String, _Node> children = <String, _Node>{};
  final List<Rule> rules = <Rule>[];
  _Node? items;

  /// Whether the validator refuses an input without this field.
  bool get required =>
      _requiredBelow ||
      rules.any((r) => r.implicit && r.schemaHint['required'] == true) &&
          !rules.any(_canBe<SometimesRule>);

  /// Whether a named field below this one is required. The validator looks
  /// for `address.city` whether `address` was sent, is null or has the rule
  /// `sometimes`; what `*` stands for it only looks for in the elements
  /// there are ([PathPattern.expand]), and never below an excluded field.
  late final bool _requiredBelow = children.values.any(
    (child) => child.required && !child._excludable,
  );

  /// Whether null is refused although the rules say `nullable`, which only
  /// skips the rules that are not implicit.
  bool get _refusesNull =>
      _requiredBelow ||
      rules.any(
        (rule) => switch (rule) {
          RequiredRule() || FilledRule() => true,
          AcceptanceRule(:final other) => other == null,
          _ => false,
        },
      );

  /// Whether a rule can drop this field, or one it is below.
  late final bool _excludable =
      rules.any(_canBe<ExcludeRule>) || (parent?._excludable ?? false);

  /// Whether [rule] is a [T], or one under some condition.
  static bool _canBe<T extends Rule>(Rule rule) => switch (rule) {
    ConditionalRule(:final rules, :final otherwise) =>
      rules.any(_canBe<T>) || otherwise.any(_canBe<T>),
    _ => rule is T,
  };

  bool get confirmed => rules.any((r) => r is ConfirmedRule);

  Map<String, Object?> toSchema({bool isRoot = false}) {
    final schema = <String, Object?>{};
    for (final rule in rules) {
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
        schema[key] = value;
      }
    }
    if (children.isNotEmpty || isRoot) {
      schema['type'] = 'object';
      final properties = <String, Object?>{};
      final required = <String>[];
      for (final MapEntry(key: name, value: child) in children.entries) {
        properties[name] = child.toSchema();
        if (child.required) {
          required.add(name);
        }
        if (child.confirmed) {
          final confirmation = '${name}_confirmation';
          properties[confirmation] = <String, Object?>{
            if (child.typeName != null) 'type': child.typeName,
            'description': 'Must match `$name`.',
          };
          if (child.required) {
            required.add(confirmation);
          }
        }
      }
      schema['properties'] = properties;
      if (required.isNotEmpty) {
        schema['required'] = required;
      }
    }
    final itemNode = items;
    if (itemNode != null) {
      schema['type'] = 'array';
      schema['items'] = itemNode.toSchema();
    }
    if (schema['type'] == null && rules.any((r) => r is ArrayRule)) {
      // Laravel's `array` is a JSON array or object.
      schema['type'] = ['array', 'object'];
    }
    _applyBounds(schema);
    if (!_refusesNull && rules.any((r) => r is NullableRule)) {
      final type = schema['type'];
      if (type is List<Object?>) {
        schema['type'] = [...type, 'null'];
      } else if (type is String) {
        schema['type'] = [type, 'null'];
      } else if (type == null) {
        schema['nullable'] = true;
      }
    }
    return schema;
  }

  /// The schema type implied by the rules alone (before bounds/nullable).
  String? get typeName {
    for (final rule in rules) {
      final type = rule.schemaHint['type'];
      if (type is String) {
        return type;
      }
    }
    return items != null ? 'array' : (children.isNotEmpty ? 'object' : null);
  }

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
      'string' => ('minLength', 'maxLength'),
      'array' => ('minItems', 'maxItems'),
      'integer' || 'number' => ('minimum', 'maximum'),
      _ => (null, null),
    };
    if (minKey == null || maxKey == null) {
      return; // Laravel's size rules depend on the type; unknown here.
    }
    for (final rule in rules) {
      switch (rule) {
        case MinRule(:final min):
          schema[minKey] = min;
        case MaxRule(:final max):
          schema[maxKey] = max;
        case BetweenRule(:final min, :final max):
          schema[minKey] = min;
          schema[maxKey] = max;
        case SizeRule(:final size):
          schema[minKey] = size;
          schema[maxKey] = size;
        default:
          break;
      }
    }
  }
}
