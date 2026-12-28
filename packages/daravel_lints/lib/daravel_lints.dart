/// Daravel lint rules and architecture checks (BLUEPRINT_V2 §11).
///
/// Rules run on the AST from `package:analyzer` and are executed by
/// `dartisan lint`, by `daravel_test`'s architecture helpers and in CI.
/// (IDE squiggles need the analyzer plugin API of Dart 3.10+; until then the
/// rules run as a command.)
///
/// Silence a finding with `// daravel-lint-ignore: <rule>` on the same line,
/// on the line above, or on the line above the statement that holds the
/// finding (above the declaration, for a finding in no statement, such as
/// one in a field's initializer). Above a statement or declaration the
/// comment must be a `//` comment on a line of its own that begins with
/// `daravel-lint-ignore:`. A comment at the end of the previous statement's
/// last line, where `dart format` moves a trailing comment when it splits
/// a statement, does not silence the statement below it, so write the
/// comment above the statement. The two older placements are looser: they
/// read the whole line and take the marker anywhere on it, so such a
/// comment still silences a finding on the very next line.
library;

import 'dart:io';
import 'dart:math' show max, min;

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:path/path.dart' as p;
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'src/app_folders.dart';
import 'src/column_conditions.dart';
import 'src/column_judge_work.dart';
import 'src/ignore_comments.dart';
import 'src/lint_config.dart' show registryRuleName;
import 'src/lint_fix.dart';
import 'src/model_columns.dart';
import 'src/rule_chain.dart';
import 'src/rule_parameters.dart';

export 'src/app_folders.dart';
export 'src/lint_config.dart';
export 'src/lint_fix.dart';
export 'src/model_columns.dart';
export 'src/rule_chain.dart' show ruleChainSource;

/// One finding.
final class LintIssue {
  /// A finding of [rule] at a line and column.
  const LintIssue({
    required this.rule,
    required this.message,
    required this.path,
    required this.line,
    required this.column,
  });

  /// The rule that found it.
  final String rule;

  /// What is wrong and how to fix it.
  final String message;

  /// Path relative to the linted root (`/` separators).
  final String path;

  /// The line, from 1.
  final int line;

  /// The column, from 1.
  final int column;

  @override
  String toString() => '$path:$line:$column  $rule  $message';
}

/// A rule run against one parsed file.
abstract base class LintRule {
  /// Rules are usually const.
  const LintRule();

  /// The rule's name, used by `// daravel-lint-ignore: <name>`.
  String get name;

  /// What the rule checks.
  String get description;

  /// Whether the rule applies to [relativePath] (`lib/app/x.dart`).
  bool appliesTo(String relativePath) => true;

  /// Reports findings through [report].
  void check(
    CompilationUnit unit,
    void Function(AstNode node, String message) report,
  );

  /// Reports findings at a source offset, for rules that point inside a
  /// node (a position in a long string literal). The default reports each
  /// [check] finding at the start of its node.
  void checkAt(
    CompilationUnit unit,
    void Function(int offset, String message) report,
  ) => check(unit, (node, message) => report(node.offset, message));

  /// The fix for the finding [check] reported on [node] in [unit], or null
  /// when the rule offers none there. A rule offers a fix only where it
  /// certainly keeps the code's meaning and compiles; most rules offer
  /// none:
  /// - `prefer_sql_identifier`: whether a computed name is safe is the
  ///   application's to decide;
  /// - `no_print_in_app`: the log level cannot be guessed;
  /// - `invalid_validation_rule`: a guessed rule name can be the wrong one;
  /// - `registry_entry_missing`: not a finding in one file (`make:*` and
  ///   the registries write the entry).
  LintFix? fixFor(CompilationUnit unit, AstNode node) => null;

  /// The fix of every finding in [unit] that has one, in the order [check]
  /// reports them (combine them with [LintFixMerger]).
  List<LintFix> fixesIn(CompilationUnit unit) {
    final fixes = <LintFix>[];
    check(unit, (node, _) {
      final fix = fixFor(unit, node);
      if (fix != null) {
        fixes.add(fix);
      }
    });
    return fixes;
  }
}

/// `import 'dart:mirrors'` breaks AOT compilation (ADR: zero reflection).
final class NoDartMirrors extends LintRule {
  /// `no_dart_mirrors`: Daravel compiles ahead of time, without reflection.
  const NoDartMirrors();

  @override
  String get name => 'no_dart_mirrors';

  @override
  String get description => 'dart:mirrors is unavailable in AOT binaries.';

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    for (final directive in unit.directives) {
      if (directive is NamespaceDirective &&
          directive.uri.stringValue == 'dart:mirrors') {
        report(
          directive,
          'dart:mirrors is not supported in AOT builds; use explicit registries.',
        );
      }
    }
  }
}

/// A column name written as a string in a model query where the model's
/// typed column means the same: `User.query().where('email', x)` →
/// `User.where(User.cols.email, x)`, which the editor completes and the
/// compiler checks (a misspelt column does not compile).
///
/// Reported only on a query rooted at a model of [index] (`User.query()`,
/// `User.where(...)`), for a column that model's `cols` record holds, and
/// in a method that takes a typed column ([firstArgument],
/// [listArgument]); `whereIn`, `whereNull` and the like take a `String`
/// and are left alone. So the editor's fix always compiles and keeps the
/// query.
///
/// Opt-in (on in new projects). Built for a project by
/// [StringColumnName.forProject], which reads its models.
final class StringColumnName extends LintRule {
  /// The rule over the models of [index].
  StringColumnName(this.index);

  /// The rule for the project at [root] and what went wrong reading its
  /// models: a model that cannot be read leaves the rule silent for it,
  /// with that warning, rather than failing the lint.
  static (StringColumnName, String?) forProject(String root) {
    try {
      return (StringColumnName(ModelColumnIndex.scan(root)), null);
    } on FileSystemException catch (error) {
      return (
        StringColumnName(
          ModelColumnIndex(const <String, Map<String, String>>{}),
        ),
        'string_column_name: could not read the models (${error.message}); '
            'the rule checks nothing.',
      );
    }
  }

  /// The models and their `cols`.
  final ModelColumnIndex index;

  /// Methods whose first argument is a column (`pluck` also its second).
  static const Set<String> firstArgument = {
    'where',
    'orWhere',
    'orderBy',
    'orderByDesc',
    'latest',
    'oldest',
    'pluck',
    'increment',
    'decrement',
    'min',
    'max',
    'sum',
    'avg',
    'count',
  };

  /// Methods whose first argument is a list of columns.
  static const Set<String> listArgument = {'select', 'groupBy'};

  @override
  String get name => 'string_column_name';

  @override
  String get description =>
      'Write a model column as its typed token (User.cols.email), not a '
      'string.';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    void column(String model, Expression? argument) {
      if (argument is! SimpleStringLiteral) {
        return;
      }
      final field = index.fieldOf(model, argument.value);
      if (field != null) {
        report(
          argument,
          'Use $model.cols.$field: the editor completes it and a misspelt '
          'column does not compile.',
        );
      }
    }

    unit.accept(
      _Visitor(
        onMethod: (node) {
          final method = node.methodName.name;
          final isFirst = firstArgument.contains(method);
          if (!isFirst && !listArgument.contains(method)) {
            return;
          }
          final model = _modelOf(node.target);
          final arguments = node.argumentList.arguments;
          if (model == null || arguments.isEmpty) {
            return;
          }
          final first = arguments.first.argumentExpression;
          if (isFirst) {
            column(model, first);
            if (method == 'pluck' && arguments.length > 1) {
              column(model, arguments[1].argumentExpression);
            }
          } else if (first is ListLiteral) {
            for (final item in first.elements.whereType<Expression>()) {
              column(model, item);
            }
          }
        },
      ),
    );
  }

  /// The string replaced by the token the finding names
  /// (`User.cols.email`), written with the model's name as the query
  /// chain writes it, so it names the same class and needs no import. Not
  /// offered in a list typed to hold strings (`<String>['id']`), nor in a
  /// constant context it cannot leave by removing the `const` of the
  /// enclosing list (`User.cols.email` is not a constant); when the fix
  /// removes that `const`, its message says so. The token runs the same
  /// SQL with the same bindings as the string, in every method the rule
  /// reports (`string_column_equivalence_test` in `daravel`).
  @override
  LintFix? fixFor(CompilationUnit unit, AstNode node) {
    if (node is! SimpleStringLiteral) {
      return null;
    }
    final list = node.parent is ListLiteral
        ? node.parent! as ListLiteral
        : null;
    final arguments = (list ?? node).parent;
    final call = arguments?.parent;
    if (arguments is! ArgumentList || call is! MethodInvocation) {
      return null;
    }
    final method = call.methodName.name;
    final position = arguments.arguments.indexOf(list ?? node);
    final reported = list == null
        ? firstArgument.contains(method) &&
              (position == 0 || (position == 1 && method == 'pluck'))
        : listArgument.contains(method) && position == 0;
    final model = reported ? _modelOf(call.target) : null;
    final field = model == null ? null : index.fieldOf(model, node.value);
    final elementType = list?.typeArguments?.arguments;
    if (field == null ||
        (elementType != null &&
            RegExp(r'^String\??$')
                .hasMatch(elementType.first.toSource().replaceAll(' ', '')))) {
      return null;
    }
    final leave = leaveConstantContext(node);
    if (leave == null) {
      return null;
    }
    final text = '$model.cols.$field';
    return LintFix(
      leave.isEmpty ? 'Write as $text' : 'Write as $text (removes const)',
      [LintEdit(node.offset, node.length, text), ...leave],
    );
  }

  /// The model a query chain starts from: `User` in `User.query()...` or
  /// `User.where(...)...`.
  String? _modelOf(Expression? target) {
    var current = target;
    while (current is MethodInvocation) {
      final inner = current.target;
      if (inner is SimpleIdentifier) {
        return index.models.contains(inner.name) ? inner.name : null;
      }
      current = inner;
    }
    return current is SimpleIdentifier && index.models.contains(current.name)
        ? current.name
        : null;
  }
}

/// A string rule list (`'required|email|max:255'`) where a `Rules` chain
/// means the same: `Rules.required().email().max(255)`, which the editor
/// completes and the compiler checks. Reported only where
/// [ruleChainSource] writes that chain (not for `regex`, an unknown rule
/// or a non-numeric `min`), so the editor's fix always keeps the meaning.
///
/// Opt-in (on in new projects): `diagnostics: string_validation_rule: true`.
final class StringValidationRule extends LintRule {
  /// `string_validation_rule`: rules as a `Rules` chain.
  const StringValidationRule();

  @override
  String get name => 'string_validation_rule';

  @override
  String get description =>
      'Write validation rules as a Rules chain, not a string.';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    InvalidValidationRule.forEachRuleString(unit, (literal, dsl) {
      final chain = ruleChainSource(dsl);
      if (chain != null) {
        report(literal, 'Write the rules as a Rules chain: $chain');
      }
    });
  }

  /// The literal replaced by its `Rules` chain ([ruleChainSource], the
  /// text the finding shows), with `package:daravel/daravel.dart` named as
  /// the file imports it (its prefix; an import added when there is none).
  /// Not offered where the chain would not compile or would change the
  /// code's meaning:
  /// - a string that is not one plain literal (interpolated, adjacent
  ///   strings, a concatenation);
  /// - a list or map typed to hold strings, by its own type arguments
  ///   (`<String>[...]`, `<String, String>{...}`) or by the declaration it
  ///   initializes or returns from: a variable or field
  ///   (`final Map<String, String> r = {...}`, `List<String> x = [...]`),
  ///   a method, getter or function, top-level or local (an override of
  ///   `rules()` may narrow it to `Map<String, String>`), since the literal
  ///   is inferred from that type;
  /// - a constant context it cannot leave by removing the `const` of the
  ///   enclosing literal (a `const` variable, a `const` constructor call);
  ///   when the fix removes that `const`, its message says so;
  /// - a file whose import of `package:daravel/daravel.dart` hides `Rules`.
  ///
  /// Limit: without resolution the rule cannot see a type that reaches the
  /// literal from elsewhere, such as a map passed to a parameter typed
  /// `Map<String, String>` of the application's own function, or assigned
  /// to an existing variable. There the fix can produce code that does not
  /// compile; the editor shows the error at once, and `dartisan lint --fix`
  /// analyzes the result again and reverts a file it broke.
  @override
  LintFix? fixFor(CompilationUnit unit, AstNode node) {
    if (node is! SimpleStringLiteral) {
      return null;
    }
    final chain = ruleChainSource(node.value);
    if (chain == null || _typedAsStrings(node)) {
      return null;
    }
    final name = daravelName(unit, 'Rules');
    final leave = leaveConstantContext(node);
    if (name == null || leave == null) {
      return null;
    }
    final text = '${name.prefix}$chain';
    return LintFix(
      leave.isEmpty ? 'Write as $text' : 'Write as $text (removes const)',
      [LintEdit(node.offset, node.length, text), ...leave, ?name.addImport],
    );
  }

  /// Whether [literal] sits in a list or map typed to hold strings, where a
  /// `Rule` would not compile.
  static bool _typedAsStrings(SimpleStringLiteral literal) {
    bool strings(TypeAnnotation? type) =>
        RegExp(r'^String\??$')
            .hasMatch(type?.toSource().replaceAll(' ', '') ?? '');
    bool stringLists(TypeAnnotation? type) =>
        RegExp(r'<String\??>')
            .hasMatch(type?.toSource().replaceAll(' ', '') ?? '');
    final parent = literal.parent;
    if (parent is ListLiteral) {
      if (parent.typeArguments case TypeArgumentList(:final arguments)) {
        return arguments.length == 1 && strings(arguments.single);
      }
      final entry = parent.parent;
      if (entry is MapLiteralEntry && entry.parent is SetOrMapLiteral) {
        final types = _typeArguments(entry.parent! as SetOrMapLiteral);
        return types.length == 2 && stringLists(types[1]);
      }
      final types = _typeArguments(parent);
      return types.length == 1 && strings(types.single);
    }
    if (parent is MapLiteralEntry && parent.parent is SetOrMapLiteral) {
      final types = _typeArguments(parent.parent! as SetOrMapLiteral);
      return types.length == 2 && strings(types[1]);
    }
    return false;
  }

  /// The type arguments [literal] has: its own, or those of the type
  /// declared where it is written, since it is inferred from that type.
  static List<TypeAnnotation> _typeArguments(TypedLiteral literal) {
    if (literal.typeArguments case TypeArgumentList(:final arguments)) {
      return arguments;
    }
    final declared = _declaredType(literal);
    return declared is NamedType
        ? declared.typeArguments?.arguments ?? const []
        : const [];
  }

  /// The type declared for the place [expression] is written in: the
  /// variable or field it initializes, or the method, getter or function
  /// (top-level or local) it is returned from.
  static TypeAnnotation? _declaredType(Expression expression) {
    TypeAnnotation? returnType(FunctionBody? body) => switch (body?.parent) {
      MethodDeclaration(:final returnType) => returnType,
      FunctionExpression(parent: FunctionDeclaration(:final returnType)) =>
        returnType,
      _ => null,
    };
    return switch (expression.parent) {
      VariableDeclaration(
        parent: VariableDeclarationList(:final type),
        :final initializer,
      )
          when identical(initializer, expression) =>
        type,
      final ExpressionFunctionBody body => returnType(body),
      final ReturnStatement statement => returnType(
        statement.thisOrAncestorOfType<FunctionBody>(),
      ),
      _ => null,
    };
  }
}

/// `print()` in application code bypasses logging (redaction, context).
final class NoPrintInApp extends LintRule {
  /// `no_print_in_app`: application code logs through `Log`.
  const NoPrintInApp();

  @override
  String get name => 'no_print_in_app';

  @override
  String get description => 'Use Log instead of print in lib/.';

  @override
  bool appliesTo(String relativePath) => relativePath.startsWith('lib/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    unit.accept(
      _Visitor(
        onMethod: (node) {
          if (node.target == null && node.methodName.name == 'print') {
            report(
              node,
              'Use Log.info/debug instead of print (redaction and request context).',
            );
          }
        },
      ),
    );
  }
}

/// Mutable statics leak state between requests in long-running workers
/// (Octane-style pitfall).
final class NoMutableStaticInApp extends LintRule {
  /// `no_mutable_static_in_app`: static state is not shared between isolates.
  const NoMutableStaticInApp();

  @override
  String get name => 'no_mutable_static_in_app';

  @override
  String get description =>
      'Static fields in lib/app must be final or const, and not collect '
      'state in a collection.';

  @override
  bool appliesTo(String relativePath) => relativePath.startsWith('lib/app/');

  /// Where the state belongs instead: each isolate (`APP_ISOLATES` > 1) and
  /// each server has its own copy of a static.
  static const String replacement =
      'With APP_ISOLATES > 1 each isolate has its own copy. Keep shared '
      "state in a shared store: Cache.store('process') (one machine) or "
      'Redis (several), RateLimiter for counters and limits, '
      'Auth.jwtGuard().invalidate() for revoked tokens, or the container '
      'for per-request services.';

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    void inspect(VariableDeclarationList list, String kind) {
      if (list.isConst) {
        return;
      }
      for (final variable in list.variables) {
        final label = '$kind `${variable.name.lexeme}`';
        if (!list.isFinal) {
          report(variable, '$label is mutable state. $replacement');
        } else if (_emptyMutableCollection(variable.initializer)) {
          report(
            variable,
            '$label is final but starts as an empty collection that '
            'collects state. $replacement',
          );
        }
      }
    }

    unit.accept(
      _Visitor(
        onField: (node) {
          if (node.isStatic) {
            inspect(node.fields, 'Static field');
          }
        },
        onTopLevel: (node) => inspect(node.variables, 'Top-level variable'),
      ),
    );
  }

  /// `{}`, `[]`, `<K, V>{}`, `Map()`, `<T>[]` without `const`: a lookup
  /// table with entries stays allowed.
  static bool _emptyMutableCollection(Expression? initializer) =>
      switch (initializer) {
        SetOrMapLiteral(:final constKeyword, :final elements) =>
          constKeyword == null && elements.isEmpty,
        ListLiteral(:final constKeyword, :final elements) =>
          constKeyword == null && elements.isEmpty,
        InstanceCreationExpression(:final keyword, :final constructorName) =>
          keyword?.lexeme != 'const' &&
              _collectionTypes.contains(constructorName.type.name.lexeme),
        MethodInvocation(:final methodName, :final target) =>
          target == null && _collectionTypes.contains(methodName.name),
        _ => false,
      };

  static const Set<String> _collectionTypes = <String>{
    'Map',
    'Set',
    'List',
    'HashMap',
    'HashSet',
    'LinkedHashMap',
    'LinkedHashSet',
    'Queue',
    'ListQueue',
  };
}

/// String interpolation into raw SQL is an injection risk; pass bindings.
final class NoSqlStringInterpolation extends LintRule {
  /// `no_sql_string_interpolation`: values go in bindings, never in the SQL.
  const NoSqlStringInterpolation();

  /// The methods taking raw SQL.
  static const Set<String> sqlMethods = <String>{
    ...genericSqlMethods,
    'selectRaw',
    'whereRaw',
    'orWhereRaw',
    'havingRaw',
    'orderByRaw',
    'groupByRaw',
    'fromRaw',
    // Nothing is bound in DB.unprepared: a value in its SQL is never safe.
    'unprepared',
    // Unresolved ASTs parse `RawExpression(...)` as an invocation.
    'RawExpression',
  };

  /// Names common outside SQL (a model's own `raw('column')`, a UI
  /// `select(...)`): they count only on a database receiver, that is `DB`,
  /// a variable named like a connection or query builder, or a builder
  /// chain (`DB.table('t')`, `User.query()`).
  static const Set<String> genericSqlMethods = <String>{
    'select',
    'statement',
    'insertGetId',
    'raw',
  };

  static final RegExp _dbReceiverName = RegExp(
    r'^(db|database|conn|connection|query|builder|qb|q|schema)$|'
    r'(Query|Builder|Connection|Db|DB)$',
  );

  static const Set<String> _builderMethods = <String>{
    'table',
    'query',
    'newQuery',
    'connection',
    'from',
    'select',
    'join',
    'leftJoin',
    'orderBy',
    'groupBy',
  };

  @override
  String get name => 'no_sql_string_interpolation';

  @override
  String get description => 'Raw SQL must use bindings, not interpolation.';

  /// Application code only: framework internals (`lib/src/`) build SQL from
  /// grammar-quoted identifiers with bound values.
  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  /// An interpolated name counts as a `const` by the declaration it refers
  /// to, as [PreferSqlIdentifier] judges it (#737, #875): in a resolved
  /// unit (the editor plugin) its element, in a parsed one (`dartisan
  /// lint`) the declaration in scope at the use. A `const` of the same
  /// name elsewhere in the file does not count.
  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    final constant = _ColumnJudge(unit)._constant;
    void inspect(AstNode node, String callee, NodeList<Argument> arguments) {
      if (arguments.isEmpty) {
        return;
      }
      final sql = arguments.first.argumentExpression;
      if (_interpolates(sql, constant)) {
        report(
          sql,
          'SQL passed to $callee is built with interpolation/concatenation; '
          'use placeholders (? or :name) and bindings.',
        );
      }
    }

    unit.accept(
      _Visitor(
        onMethod: (node) {
          final method = node.methodName.name;
          if (sqlMethods.contains(method) &&
              (!genericSqlMethods.contains(method) ||
                  _isDbReceiver(node.realTarget))) {
            inspect(node, method, node.argumentList.arguments);
          }
        },
        onCreation: (node) {
          if (node.constructorName.type.name.lexeme == 'RawExpression') {
            inspect(node, 'RawExpression', node.argumentList.arguments);
          }
        },
      ),
    );
  }

  /// Whether [target] looks like the database: `DB`, a variable named like
  /// a connection or builder, or a chain that starts or continues a query.
  static bool _isDbReceiver(Expression? target) => switch (target) {
    null => false,
    SimpleIdentifier(:final name) => _dbReceiverName.hasMatch(name),
    PrefixedIdentifier(:final identifier) => _isDbReceiver(identifier),
    PropertyAccess(:final propertyName) => _isDbReceiver(propertyName),
    MethodInvocation(:final methodName, :final realTarget) =>
      _builderMethods.contains(methodName.name) ||
          methodName.name.startsWith('where') ||
          _isDbReceiver(realTarget),
    ParenthesizedExpression(:final expression) => _isDbReceiver(expression),
    AwaitExpression(:final expression) => _isDbReceiver(expression),
    _ => false,
  };

  /// Literals and the names [constant] takes for `const`s: SQL built only
  /// from them is compile-time text and cannot carry input.
  static bool _isConstant(
    Expression expression,
    bool Function(Identifier name) constant,
  ) => switch (expression) {
    StringLiteral() => !_interpolates(expression, constant),
    IntegerLiteral() || DoubleLiteral() || BooleanLiteral() => true,
    Identifier() => constant(expression),
    ParenthesizedExpression(:final expression) => _isConstant(
      expression,
      constant,
    ),
    _ => false,
  };

  static bool _interpolates(
    Expression expression,
    bool Function(Identifier name) constant,
  ) => switch (expression) {
    StringInterpolation(:final elements) =>
      elements.whereType<InterpolationExpression>().any(
        (element) => !_isConstant(element.expression, constant),
      ),
    AdjacentStrings(:final strings) => strings.any(
      (string) => _interpolates(string, constant),
    ),
    BinaryExpression(
      :final operator,
      :final leftOperand,
      :final rightOperand,
    ) =>
      operator.type == TokenType.PLUS &&
          ((leftOperand is StringLiteral || rightOperand is StringLiteral) &&
                  !(_isConstant(leftOperand, constant) &&
                      _isConstant(rightOperand, constant)) ||
              _interpolates(leftOperand, constant) ||
              _interpolates(rightOperand, constant)),
    ParenthesizedExpression(:final expression) => _interpolates(
      expression,
      constant,
    ),
    _ => false,
  };
}

/// `orderBy(request.query('sort'))`: a column name that is not written in
/// the code goes into the SQL text. The grammar quotes it and rejects odd
/// characters, but any existing column (`password`) still passes. This
/// reports column arguments of query builder methods that are neither a
/// string literal, a `const`, nor a `SqlIdentifier` (a name checked when it
/// is made), so a project can require every such name to go through one.
///
/// Opt-in: not part of [defaultRules]. Enable it with
/// `lintProject(root, rules: rulesWith(['prefer_sql_identifier']))`
/// or, in a test, `expectLintClean(null, ['prefer_sql_identifier'])`.
///
/// With [modelClasses] (the project's models: `dartisan lint` reads them
/// from the `models` folders under `lib/app`, the editor plugin from the
/// resolved classes) a
/// query that starts at a model's static (`Region.where(sort)`, the
/// passthrough `make:model` writes) is judged too, at the caller (#322).
final class PreferSqlIdentifier extends LintRule {
  /// `prefer_sql_identifier`: computed column names are `SqlIdentifier`s;
  /// a static of one of [modelClasses] is a query too.
  const PreferSqlIdentifier({this.modelClasses = const {}});

  /// The model classes whose statics start a query (`Region.where`).
  final Set<String> modelClasses;

  /// Builder methods and the positions of their column arguments.
  static const Map<String, List<int>> columnArguments = <String, List<int>>{
    'where': [0],
    'orWhere': [0],
    'whereIn': [0],
    'whereNotIn': [0],
    'orWhereIn': [0],
    'orWhereNotIn': [0],
    'whereNull': [0],
    'whereNotNull': [0],
    'orWhereNull': [0],
    'orWhereNotNull': [0],
    'whereBetween': [0],
    'whereNotBetween': [0],
    'orWhereBetween': [0],
    'orWhereNotBetween': [0],
    'whereLike': [0],
    'orWhereLike': [0],
    'whereNotLike': [0],
    'orWhereNotLike': [0],
    'whereDate': [0],
    'whereYear': [0],
    'whereMonth': [0],
    'whereDay': [0],
    'orWhereDate': [0],
    'orWhereYear': [0],
    'orWhereMonth': [0],
    'orWhereDay': [0],
    'whereJsonContains': [0],
    'whereJsonLength': [0],
    'orWhereJsonContains': [0],
    'orWhereJsonLength': [0],
    'whereColumn': [0, 2],
    'orWhereColumn': [0, 2],
    'having': [0],
    'orHaving': [0],
    'orderBy': [0],
    'orderByDesc': [0],
    'latest': [0],
    'oldest': [0],
    'pluck': [0, 1],
    'sum': [0],
    'avg': [0],
    'min': [0],
    'max': [0],
    'increment': [0],
    'decrement': [0],
    // A list of columns.
    'select': [0],
    'addSelect': [0],
    'groupBy': [0],
    'whereAny': [0],
    'whereAll': [0],
    'whereNone': [0],
    'orWhereAny': [0],
    'orWhereAll': [0],
    'orWhereNone': [0],
  };

  @override
  String get name => 'prefer_sql_identifier';

  @override
  String get description =>
      'Computed column names go through SqlIdentifier (opt-in).';

  /// Application code only, like `no_sql_string_interpolation`.
  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    final columns = _ColumnJudge(unit);
    void inspect(Expression column, String method) {
      if (column is ListLiteral) {
        for (final element in column.elements) {
          if (element is Expression) {
            inspect(element, method);
          }
        }
        return;
      }
      if (!columns.accepted(column)) {
        report(
          column,
          'Column passed to $method is computed; make it a '
          'SqlIdentifier(...) (or check it against a list of allowed columns).',
        );
      }
    }

    final generated = _staticsRegions(unit);
    unit.accept(
      _Visitor(
        onMethod: (node) {
          final method = node.methodName.name;
          final positions = columnArguments[method];
          final target = node.realTarget;
          // `Region.where(sort)`, or `models.Region.where(sort)` through an
          // import prefix.
          final modelStatic = switch (target) {
            SimpleIdentifier(:final name) => modelClasses.contains(name),
            PrefixedIdentifier(:final prefix, :final identifier) =>
              modelClasses.contains(identifier.name) &&
                  columns.isImportPrefix(prefix),
            _ => false,
          };
          if (positions == null ||
              !(modelStatic ||
                  NoSqlStringInterpolation._isDbReceiver(target)) ||
              generated.any((r) => node.offset >= r.$1 && node.end <= r.$2)) {
            return;
          }
          final positional = node.argumentList.arguments
              .where((a) => a is! NamedArgument)
              .map((a) => a.argumentExpression)
              .toList();
          for (final position in positions) {
            if (position < positional.length) {
              inspect(positional[position], method);
            }
          }
        },
      ),
    );
  }

  /// The `// <dartisan:statics>` regions of [unit] (start and end offsets):
  /// make:model's `where` static there forwards its argument, so the
  /// rule reports the caller, not the forwarding.
  static List<(int, int)> _staticsRegions(CompilationUnit unit) {
    final regions = <(int, int)>[];
    int? start;
    for (Token? token = unit.beginToken; token != null; token = token.next) {
      for (Token? c = token.precedingComments; c != null; c = c.next) {
        final text = c.lexeme.trim();
        if (text == '// <dartisan:statics>') {
          start = c.offset;
        } else if (text == '// </dartisan:statics>' && start != null) {
          regions.add((start, c.end));
          start = null;
        }
      }
      if (token.isEof) {
        break;
      }
    }
    return regions;
  }
}

/// Judges the column arguments of one unit for [PreferSqlIdentifier]. A
/// name counts by the declaration it refers to, never by another of the
/// same name elsewhere in the file (#737): in a resolved unit (the editor
/// plugin) by its element and the framework's types, in a parsed one
/// (`dartisan lint`) by the declaration a walk from the use outwards finds
/// first (block, case, loop, function, class, file), in the order Dart
/// puts them in scope.
final class _ColumnJudge {
  _ColumnJudge(this.unit) : resolved = unit.declaredFragment != null;

  final CompilationUnit unit;

  /// Whether [unit] carries elements and types.
  final bool resolved;

  /// The judgments made, by declaration or element: each is judged once,
  /// however many names lead to it.
  final Map<Object, bool> _judged = {};

  /// The judgments under way, so that `final a = b; final b = a;` ends.
  final Set<Object> _judging = {};

  /// The names each scope declares, by scope and by the part of it a use
  /// sits in (a constructor's initializers see more than its body).
  final Map<(AstNode, _ScopePart), Map<String, AstNode>> _scopes = {};

  /// In a resolved unit, the initializer of each variable declared in it.
  late final Map<Element, Expression> _initializers = () {
    final initializers = <Element, Expression>{};
    unit.accept(_InitializerCollector(initializers));
    return initializers;
  }();

  /// The prefixes of the unit's imports (`import '...' as models;`).
  late final Set<String> _importPrefixes = {
    for (final directive in unit.directives.whereType<ImportDirective>())
      if (directive.prefix case final prefix?) prefix.name,
  };

  /// Whether [column] is a name written in the code: a literal, a
  /// `const`, a `SqlIdentifier`, a typed column, or a choice between them.
  bool accepted(Expression column) => switch (column) {
    ParenthesizedExpression(:final expression) => accepted(expression),
    // A typed column, or its name.
    _ when typedColumn(column) => true,
    _ when typedColumnName(column) => true,
    // A method on a typed column counts only as one of its conditions,
    // never as raw SQL or anything else.
    MethodInvocation(:final target) when _onColumn(target) => _isCondition(
      column,
    ),
    // In a resolved unit, a predicate made elsewhere (a variable, a
    // parameter, a helper's result) is trusted: only the framework makes
    // one, and its column was judged where it was made.
    _ when resolved && _isFrameworkType(column.staticType, 'ColumnPredicate') =>
      true,
    // Closures (`where((q) {...})`), maps (`where({...})`) and raw SQL,
    // which `no_sql_string_interpolation` checks.
    FunctionExpression() || SetOrMapLiteral() || NullLiteral() => true,
    // In a resolved unit, what the call makes: the framework's
    // `SqlIdentifier` (through a prefix or a typedef too) or raw SQL.
    MethodInvocation() || InstanceCreationExpression() when resolved =>
      _isFrameworkType(column.staticType, 'SqlIdentifier') ||
          _isFrameworkType(column.staticType, 'RawExpression'),
    MethodInvocation(:final methodName, :final target) =>
      _parsedSqlIdentifier(methodName.name, target) ||
          methodName.name == 'raw' ||
          methodName.name == 'RawExpression',
    InstanceCreationExpression(:final constructorName) => const {
      'SqlIdentifier',
      'RawExpression',
    }.contains(constructorName.type.name.lexeme),
    PostfixExpression(:final operand) => accepted(operand),
    // A choice between accepted names is a whitelist:
    // `sort == 'name' ? 'name' : 'id'`, `switch (sort) {...}`.
    ConditionalExpression(:final thenExpression, :final elseExpression) =>
      accepted(thenExpression) && accepted(elseExpression),
    SwitchExpression(:final cases) => cases.every(
      (c) => accepted(c.expression),
    ),
    SimpleIdentifier() || PrefixedIdentifier() || PropertyAccess() =>
      resolved ? _acceptedVariable(_variableOf(column)) : _acceptedName(column),
    _ => NoSqlStringInterpolation._isConstant(column, _constant),
  };

  /// `User.cols.email`, `models.User.cols.email` (a model imported with a
  /// prefix), or `cols.email` inside the model: a column token
  /// `dartisan model:sync` generated, which `string_column_name`
  /// recommends; the compiler checks its name. `cols` must be the
  /// `static const cols` of a class: in a resolved unit its element, with
  /// the column the framework's `ModelColumn`; in a parsed one the class's
  /// declaration in the file, or, for a class declared elsewhere, an
  /// UpperCamelCase name that nothing in scope declares (after an import
  /// prefix, if any).
  bool typedColumn(Expression? expression) {
    final access = _colsAccess(expression);
    if (access == null) {
      return false;
    }
    final (cols, owner) = access;
    if (resolved) {
      // A const field is a static one.
      final field = _variableOf(cols);
      return field is FieldElement &&
          field.isConst &&
          _isFrameworkType(expression!.staticType, 'ModelColumn');
    }
    switch (owner) {
      case null:
        return _isStaticConst(_declarationOf('cols', cols));
      case SimpleIdentifier(:final name):
        final declared = _declarationOf(name, owner);
        return declared == null
            ? _isUpperCamelCase(name)
            : _isStaticConst(_memberOf(declared, 'cols'));
      case PrefixedIdentifier(:final prefix, :final identifier):
        return isImportPrefix(prefix) && _isUpperCamelCase(identifier.name);
      default:
        return false;
    }
  }

  /// The `cols` of a column access shaped like a typed column (`X.cols.c`,
  /// `p.X.cols.c`, `cols.c`) and what holds it (`null` for a bare `cols`),
  /// whether or not that holder is trusted.
  static (SimpleIdentifier, Expression?)? _colsAccess(Expression? expression) =>
      switch (expression) {
        PropertyAccess(
          target: PrefixedIdentifier(:final prefix, :final identifier),
        )
            when identifier.name == 'cols' =>
          (identifier, prefix),
        PropertyAccess(
          target: PropertyAccess(target: final target?, :final propertyName),
        )
            when propertyName.name == 'cols' =>
          (propertyName, target),
        PropertyAccess(:final SimpleIdentifier target)
            when target.name == 'cols' =>
          (target, null),
        PrefixedIdentifier(:final prefix) when prefix.name == 'cols' => (
          prefix,
          null,
        ),
        _ => null,
      };

  /// Whether [target] is a column, trusted or not: in a resolved unit one
  /// typed the framework's `ModelColumn`, in a parsed one shaped so.
  bool _onColumn(Expression? target) => resolved
      ? _isFrameworkType(target?.staticType, 'ModelColumn')
      : _colsAccess(target) != null;

  /// Whether [name] is the prefix of one of the unit's imports, not hidden
  /// by a declaration in scope.
  bool isImportPrefix(SimpleIdentifier name) => resolved
      ? name.element is PrefixElement
      : _importPrefixes.contains(name.name) &&
            _declarationOf(name.name, name) == null;

  /// `SqlIdentifier(x)` or `SqlIdentifier.tryParse(x)` in a parsed unit,
  /// also through an import prefix (`d.SqlIdentifier(x)`).
  bool _parsedSqlIdentifier(String method, Expression? target) =>
      switch (target) {
        null => method == 'SqlIdentifier',
        SimpleIdentifier(name: 'SqlIdentifier') => method == 'tryParse',
        SimpleIdentifier() =>
          method == 'SqlIdentifier' && isImportPrefix(target),
        PrefixedIdentifier(
          :final prefix,
          identifier: SimpleIdentifier(name: 'SqlIdentifier'),
        ) =>
          method == 'tryParse' && isImportPrefix(prefix),
        _ => false,
      };

  /// `User.cols.email.name`, or `cols.email.name` inside the model: the
  /// typed column's name, which `whereIn`, `whereNull` and the like take
  /// as they take a `String` (#707).
  bool typedColumnName(Expression expression) =>
      expression is PropertyAccess &&
      expression.propertyName.name == 'name' &&
      typedColumn(expression.target);

  /// A condition on a trusted typed column (`User.cols.age.gte(18)`): in a
  /// resolved unit a call that gives the framework's `ColumnPredicate`, in
  /// a parsed one a known condition, not any method on it.
  bool _isCondition(MethodInvocation call) =>
      typedColumn(call.target) &&
      (resolved
          ? _isFrameworkType(call.staticType, 'ColumnPredicate')
          : typedColumnConditions.contains(call.methodName.name));

  /// A `const` (for interpolation into a column name).
  bool _constant(Identifier name) => resolved
      ? _variableOf(name)?.isConst ?? false
      : switch (_nameDeclaration(name)) {
          VariableDeclaration(:final VariableDeclarationList parent) =>
            parent.isConst,
          _ => false,
        };

  // Resolved units.

  /// The variable (local, parameter, field, top level, or the one a getter
  /// stands for) [name] reads.
  static VariableElement? _variableOf(Expression name) {
    final element = switch (name) {
      SimpleIdentifier() => name.element,
      PrefixedIdentifier(:final identifier) => identifier.element,
      PropertyAccess(:final propertyName) => propertyName.element,
      _ => null,
    };
    return switch (element) {
      PropertyAccessorElement(:final variable) => variable,
      final VariableElement variable => variable,
      _ => null,
    };
  }

  bool _acceptedVariable(VariableElement? variable) {
    if (variable == null) {
      return false;
    }
    if (variable.isConst || _isFrameworkType(variable.type, 'SqlIdentifier')) {
      return true;
    }
    final initializer = _initializers[variable];
    return variable.isFinal &&
        initializer != null &&
        _once(variable, () => accepted(initializer));
  }

  /// Whether [type] is (or, through its supertypes or a type parameter's
  /// bound, is a subtype of) the declaration of `package:daravel` named
  /// [name]: a class of that name elsewhere does not count, nor does an
  /// unresolved type.
  static bool _isFrameworkType(DartType? type, String name) {
    // Invalid code can make a bound loop (through an alias the analyzer
    // does not untangle): a bound seen twice is no type.
    final seen = <TypeParameterElement>{};
    var walked = type;
    while (walked is TypeParameterType) {
      if (!seen.add(walked.element)) {
        return false;
      }
      walked = walked.bound;
    }
    final element = walked?.element;
    if (element is! InterfaceElement) {
      return false;
    }
    bool framework(InterfaceElement e) =>
        e.name == name &&
        e.library.uri.scheme == 'package' &&
        e.library.uri.pathSegments.first == 'daravel';
    return framework(element) ||
        element.allSupertypes.any((s) => framework(s.element));
  }

  // Parsed units.

  bool _acceptedName(Expression name) => switch (_nameDeclaration(name)) {
    VariableDeclaration(
          :final VariableDeclarationList parent,
          :final initializer,
        ) &&
        final declaration =>
      parent.isConst ||
          _isSqlIdentifierType(parent.type) ||
          (parent.isFinal &&
              initializer != null &&
              _once(declaration, () => accepted(initializer))),
    // `this.x` without a type has the field's.
    FieldFormalParameter(type: null, name: final field) && final p =>
      switch (_memberOf(_enclosingClass(p), field.lexeme)) {
        VariableDeclaration(:final VariableDeclarationList parent) =>
          _isSqlIdentifierType(parent.type),
        _ => false,
      },
    FormalParameter(:final type) ||
    DeclaredIdentifier(:final type) ||
    DeclaredVariablePattern(:final type) => _isSqlIdentifierType(type),
    MethodDeclaration(isGetter: true, :final returnType) ||
    FunctionDeclaration(
      isGetter: true,
      :final returnType,
    ) => _isSqlIdentifierType(returnType),
    _ => false,
  };

  /// The declaration [name] refers to: a name in scope, a member of a
  /// class declared in the file (`Defaults.sort`), or a member of the
  /// enclosing class (`this.sort`). Any other property (`body.sort`) is
  /// not known without types.
  AstNode? _nameDeclaration(Expression name) {
    switch (name) {
      case SimpleIdentifier():
        return _declarationOf(name.name, name);
      case PrefixedIdentifier(:final prefix, :final identifier):
        // A class's member (only a static one compiles read through the
        // class), or a member of the class a variable is declared with
        // (`Options options` → `options.sort`) when the file declares it.
        final owner = _declarationOf(prefix.name, prefix);
        final type = switch (owner) {
          VariableDeclaration(:final VariableDeclarationList parent) =>
            parent.type,
          FormalParameter(:final type) ||
          DeclaredIdentifier(:final type) => type,
          _ => null,
        };
        return switch (type) {
          NamedType(importPrefix: null, :final name) => _memberOf(
            _declarationOf(name.lexeme, type),
            identifier.name,
          ),
          _ when owner != null => _memberOf(owner, identifier.name),
          _ => null,
        };
      case PropertyAccess(target: ThisExpression(), :final propertyName):
        return _memberOf(_enclosingClass(name), propertyName.name);
      default:
        return null;
    }
  }

  /// The declaration named [name] in scope at [use]: the first scope from
  /// [use] outwards that declares it.
  AstNode? _declarationOf(String name, AstNode use) {
    for (
      AstNode? child = use, node = use.parent;
      node != null;
      child = node, node = node.parent
    ) {
      final declared = _scopeAt(node, child!)?[name];
      if (declared != null) {
        return declared;
      }
    }
    return null;
  }

  /// The names [node] puts in scope for its [child], or `null` for none.
  Map<String, AstNode>? _scopeAt(AstNode node, AstNode child) {
    final part = switch (node) {
      Block() ||
      SwitchExpressionCase() ||
      FunctionExpression() ||
      MethodDeclaration() ||
      CatchClause() ||
      CompilationUnit() => _ScopePart.all,
      ClassDeclaration() ||
      MixinDeclaration() ||
      EnumDeclaration() ||
      ExtensionDeclaration() ||
      ExtensionTypeDeclaration() => _ScopePart.all,
      // The guard sees the pattern's variables, not the case body's.
      SwitchMember() =>
        child is Statement ? _ScopePart.all : _ScopePart.pattern,
      // `if (x case final v when ...)`: in the guard and the then branch.
      IfStatement(:final caseClause?)
          when child == caseClause || child == node.thenStatement =>
        _ScopePart.all,
      IfElement(:final caseClause?)
          when child == caseClause || child == node.thenElement =>
        _ScopePart.all,
      // `this.x` and `super.x` are in scope in the initializers only.
      ConstructorDeclaration() || PrimaryConstructorBody() =>
        child is ConstructorInitializer
            ? _ScopePart.initializers
            : _ScopePart.all,
      // A non-static, non-late field initializer sees the primary
      // constructor's parameters, as its initializers do.
      FieldDeclaration(isStatic: false, :final fields)
          when !fields.isLate && _primaryConstructorOf(node) != null =>
        _ScopePart.initializers,
      // A for-in's iterable is outside its variables; a for's condition
      // and updaters are inside.
      ForStatement(:final forLoopParts, :final body)
          when child == body || _inLoopParts(child, forLoopParts) =>
        _ScopePart.all,
      ForElement(:final forLoopParts, :final body)
          when child == body || _inLoopParts(child, forLoopParts) =>
        _ScopePart.all,
      _ => null,
    };
    if (part == null) {
      return null;
    }
    // A primary constructor's body and the fields see its parameters.
    final scope = switch (node) {
      PrimaryConstructorBody(:final declaration) => declaration,
      FieldDeclaration() => _primaryConstructorOf(node),
      _ => node,
    };
    if (scope == null) {
      return null;
    }
    return _scopes[(scope, part)] ??= _declaredIn(scope, part);
  }

  /// The primary constructor of the class [member] is in, if any.
  static PrimaryConstructorDeclaration? _primaryConstructorOf(AstNode member) =>
      switch (member.parent?.parent) {
        ClassDeclaration(:final PrimaryConstructorDeclaration namePart) ||
        EnumDeclaration(:final PrimaryConstructorDeclaration namePart) ||
        ExtensionTypeDeclaration(
          :final PrimaryConstructorDeclaration namePart,
        ) => namePart,
        _ => null,
      };

  /// Whether [child] is a for's [parts] whose condition and updaters see
  /// its variables (a for-in's iterable does not).
  static bool _inLoopParts(AstNode child, ForLoopParts parts) =>
      child == parts &&
      (parts is ForPartsWithDeclarations || parts is ForPartsWithPattern);

  /// The names [node] declares, for the [part] of it a use sits in. The
  /// first declaration of a name wins.
  Map<String, AstNode> _declaredIn(AstNode node, _ScopePart part) {
    final names = <String, AstNode>{};
    void add(Token? name, AstNode declaration) {
      if (name != null) {
        ColumnJudgeWork.names++;
        names.putIfAbsent(name.lexeme, () => declaration);
      }
    }

    void variables(VariableDeclarationList list) {
      for (final variable in list.variables) {
        add(variable.name, variable);
      }
    }

    void pattern(DartPattern pattern) =>
        pattern.accept(_PatternVariables(names));
    void statements(NodeList<Statement> statements) {
      for (final statement in statements) {
        switch (statement.unlabeled) {
          case VariableDeclarationStatement(variables: final list):
            variables(list);
          case FunctionDeclarationStatement(:final functionDeclaration):
            add(functionDeclaration.name, functionDeclaration);
          case PatternVariableDeclarationStatement(:final declaration):
            pattern(declaration.pattern);
          default:
        }
      }
    }

    void parameters(FormalParameterList? list, {bool initializing = false}) {
      for (final parameter in list?.parameters ?? const <FormalParameter>[]) {
        if (initializing ||
            (parameter is! FieldFormalParameter &&
                parameter is! SuperFormalParameter)) {
          add(parameter.name, parameter);
        }
      }
    }

    switch (node) {
      case Block():
        statements(node.statements);
      case SwitchMember():
        // The case body's own declarations come before the pattern's.
        if (part == _ScopePart.all) {
          statements(node.statements);
        }
        if (node is SwitchPatternCase) {
          pattern(node.guardedPattern.pattern);
        }
      case SwitchExpressionCase(:final guardedPattern):
        pattern(guardedPattern.pattern);
      case IfStatement(:final caseClause?) || IfElement(:final caseClause?):
        pattern(caseClause.guardedPattern.pattern);
      case FunctionExpression(parameters: final list) ||
          MethodDeclaration(parameters: final list):
        parameters(list);
      case ConstructorDeclaration(parameters: final list) ||
          PrimaryConstructorDeclaration(formalParameters: final list):
        parameters(list, initializing: part == _ScopePart.initializers);
      case ForStatement(:final forLoopParts) || ForElement(:final forLoopParts):
        switch (forLoopParts) {
          case ForEachPartsWithDeclaration(:final loopVariable):
            add(loopVariable.name, loopVariable);
          case ForPartsWithDeclarations(variables: final list):
            variables(list);
          case ForEachPartsWithPattern(pattern: final p):
            pattern(p);
          case ForPartsWithPattern(variables: final declaration):
            pattern(declaration.pattern);
          default:
        }
      case CatchClause(:final exceptionParameter, :final stackTraceParameter):
        for (final parameter in [exceptionParameter, stackTraceParameter]) {
          if (parameter != null) {
            add(parameter.name, parameter);
          }
        }
      case ClassDeclaration() ||
          MixinDeclaration() ||
          EnumDeclaration() ||
          ExtensionDeclaration() ||
          ExtensionTypeDeclaration():
        names.addAll(_membersOf(node));
      case CompilationUnit(:final declarations):
        for (final declaration in declarations) {
          switch (declaration) {
            case TopLevelVariableDeclaration(variables: final list):
              variables(list);
            // A setter is no name to read: a getter of that name is.
            case FunctionDeclaration(isSetter: true):
              break;
            case FunctionDeclaration(:final name) ||
                MixinDeclaration(:final name) ||
                TypeAlias(:final name):
              add(name, declaration);
            case ClassDeclaration(:final namePart) ||
                EnumDeclaration(:final namePart) ||
                ExtensionTypeDeclaration(:final namePart):
              add(namePart.typeName, declaration);
            case ExtensionDeclaration(:final name):
              add(name, declaration);
            default:
          }
        }
      default:
    }
    return names;
  }

  /// The members of the class-like [declaration]: its fields, methods and
  /// accessors, enum values, and the fields its primary constructor
  /// declares.
  Map<String, AstNode> _membersOf(AstNode declaration) {
    final names = <String, AstNode>{};
    void add(Token name, AstNode member) {
      ColumnJudgeWork.names++;
      names.putIfAbsent(name.lexeme, () => member);
    }

    final (members, constants, namePart) = switch (declaration) {
      ClassDeclaration(:final body, :final namePart) => (
        body.members,
        null,
        namePart,
      ),
      MixinDeclaration(:final body) ||
      ExtensionDeclaration(:final body) => (body.members, null, null),
      EnumDeclaration(:final body, :final namePart) => (
        body.members,
        body.constants,
        namePart,
      ),
      ExtensionTypeDeclaration(:final body, :final namePart) => (
        body.members,
        null,
        namePart,
      ),
      _ => (null, null, null),
    };
    for (final member in members ?? const <ClassMember>[]) {
      switch (member) {
        case FieldDeclaration(:final fields):
          for (final variable in fields.variables) {
            add(variable.name, variable);
          }
        // A setter is no name to read: a getter of that name is.
        case MethodDeclaration(isSetter: true):
          break;
        case MethodDeclaration(:final name):
          add(name, member);
        default:
      }
    }
    for (final constant in constants ?? const <EnumConstantDeclaration>[]) {
      add(constant.name, constant);
    }
    if (namePart is PrimaryConstructorDeclaration) {
      // An extension type's representation; a class's `final`/`var` one.
      for (final parameter in namePart.formalParameters.parameters) {
        if (parameter.name case final name?
            when declaration is ExtensionTypeDeclaration ||
                parameter.finalKeyword != null ||
                parameter.varKeyword != null) {
          add(name, parameter);
        }
      }
    }
    return names;
  }

  /// The member of the class-like [declaration] named [name]; any other
  /// declaration has none.
  AstNode? _memberOf(AstNode? declaration, String name) =>
      declaration == null || !_isClass(declaration)
      ? null
      : (_scopes[(declaration, _ScopePart.all)] ??= _declaredIn(
          declaration,
          _ScopePart.all,
        ))[name];

  static AstNode? _enclosingClass(AstNode node) =>
      node.thisOrAncestorMatching(_isClass);

  static bool _isClass(AstNode node) =>
      node is ClassDeclaration ||
      node is MixinDeclaration ||
      node is EnumDeclaration ||
      node is ExtensionDeclaration ||
      node is ExtensionTypeDeclaration;

  static bool _isUpperCamelCase(String name) {
    final first = name.codeUnitAt(0);
    return first >= 0x41 && first <= 0x5A;
  }

  /// A `static const` field (a const field is a static one).
  static bool _isStaticConst(AstNode? declaration) =>
      declaration is VariableDeclaration &&
      declaration.isConst &&
      declaration.parent?.parent is FieldDeclaration;

  static bool _isSqlIdentifierType(TypeAnnotation? type) =>
      type is NamedType && type.name.lexeme == 'SqlIdentifier';

  /// [judge] for [declaration], once: a judgment made is kept, and one
  /// under way (a declaration that refers to itself through others) is
  /// `false`.
  bool _once(Object declaration, bool Function() judge) {
    final judged = _judged[declaration];
    if (judged != null) {
      return judged;
    }
    if (!_judging.add(declaration)) {
      return false;
    }
    try {
      ColumnJudgeWork.judgments++;
      return _judged[declaration] = judge();
    } finally {
      _judging.remove(declaration);
    }
  }
}

/// The part of a scope a use sits in: a constructor's initializers see its
/// `this.x` and `super.x` parameters, a switch guard the case's pattern
/// but not its body.
enum _ScopePart { all, initializers, pattern }

/// Collects the variables a pattern binds, by name.
final class _PatternVariables extends RecursiveAstVisitor<void> {
  _PatternVariables(this.names);

  final Map<String, AstNode> names;

  @override
  void visitDeclaredVariablePattern(DeclaredVariablePattern node) {
    names.putIfAbsent(node.name.lexeme, () => node);
    super.visitDeclaredVariablePattern(node);
  }
}

/// Collects the initializer of each variable a resolved unit declares.
final class _InitializerCollector extends RecursiveAstVisitor<void> {
  _InitializerCollector(this.initializers);

  final Map<Element, Expression> initializers;

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    final element = node.declaredFragment?.element;
    final initializer = node.initializer;
    if (element != null && initializer != null) {
      initializers[element] = initializer;
    }
    super.visitVariableDeclaration(node);
  }
}

/// Validation rule strings (`'required|emial|max:255'`) are parsed when
/// the route or request is defined; this reports unknown names and missing
/// or malformed arguments before that, in `.rules({...})`,
/// `.validate({...})`, `Validator(data, {...})` and `FormRequest.rules()`.
final class InvalidValidationRule extends LintRule {
  /// `invalid_validation_rule`: unknown rules and wrong arguments in rule
  /// strings.
  const InvalidValidationRule();

  /// Every name `RuleParser.parseOne` accepts (kept equal by
  /// `packages/daravel/test/validation/rule_names_lint_test.dart`).
  static const Set<String> knownRules = <String>{
    'required',
    'nullable',
    'sometimes',
    'bail',
    'present',
    'filled',
    'prohibited',
    'accepted',
    'accepted_if',
    'active_url',
    'current_password',
    'dimensions',
    'declined',
    'declined_if',
    'required_if',
    'required_unless',
    'required_with',
    'required_without',
    'string',
    'integer',
    'int',
    'numeric',
    'boolean',
    'bool',
    'array',
    'list',
    'map',
    'object',
    'email',
    'url',
    'file',
    'image',
    'mimes',
    'mimetypes',
    'extensions',
    'uuid',
    'ulid',
    'ip',
    'ipv4',
    'ipv6',
    'json',
    'alpha',
    'alpha_num',
    'alpha_dash',
    'ascii',
    'lowercase',
    'uppercase',
    'regex',
    'not_regex',
    'min',
    'max',
    'between',
    'size',
    'digits',
    'digits_between',
    'gt',
    'gte',
    'lt',
    'lte',
    'decimal',
    'multiple_of',
    'min_digits',
    'max_digits',
    'max_bytes',
    'date_equals',
    'timezone',
    'required_with_all',
    'required_without_all',
    'required_if_accepted',
    'present_if',
    'prohibited_if',
    'prohibited_unless',
    'prohibits',
    'missing',
    'missing_if',
    'missing_unless',
    'missing_with',
    'missing_with_all',
    'present_unless',
    'present_with',
    'present_with_all',
    'prohibited_if_accepted',
    'prohibited_if_declined',
    'required_if_declined',
    'required_array_keys',
    'contains',
    'doesnt_contain',
    'doesnt_start_with',
    'doesnt_end_with',
    'in_array',
    'in_array_keys',
    'array_keys',
    'hex_color',
    'mac_address',
    'encoding',
    'base64',
    'exclude',
    'exclude_if',
    'exclude_unless',
    'exclude_with',
    'exclude_without',
    'in',
    'not_in',
    'distinct',
    'confirmed',
    'same',
    'different',
    'starts_with',
    'ends_with',
    'date',
    'date_format',
    'after',
    'after_or_equal',
    'before',
    'before_or_equal',
    'unique',
    'exists',
    'password',
  };

  /// Rules that need at least this many arguments.
  static const Map<String, int> requiredArguments = <String, int>{
    'accepted_if': 2,
    'declined_if': 2,
    'required_if': 2,
    'required_unless': 2,
    'required_with': 1,
    'required_without': 1,
    // `requireParameterCount` in laravel/framework 13.x
    // `ValidatesAttributes`.
    'missing_if': 2,
    'missing_unless': 2,
    'missing_with': 1,
    'missing_with_all': 1,
    'present_unless': 2,
    'present_with': 1,
    'present_with_all': 1,
    'prohibited_if_accepted': 1,
    'prohibited_if_declined': 1,
    'required_if_declined': 1,
    'in_array': 1,
    'encoding': 1,
    'dimensions': 1,
    'array_keys': 1,
    'mimes': 1,
    'mimetypes': 1,
    'extensions': 1,
    'regex': 1,
    'not_regex': 1,
    'min': 1,
    'max': 1,
    'between': 2,
    'size': 1,
    'digits': 1,
    'digits_between': 2,
    'max_bytes': 1,
    'in': 1,
    'not_in': 1,
    'same': 1,
    'different': 1,
    'starts_with': 1,
    'ends_with': 1,
    'after': 1,
    'after_or_equal': 1,
    'before': 1,
    'before_or_equal': 1,
    'unique': 1,
    'exists': 1,
  };

  /// Rules whose arguments must be numbers (`int` for the digits rules).
  static const Set<String> numericArguments = <String>{
    'min',
    'max',
    'between',
    'size',
  };

  /// The rules whose arguments must be integers.
  static const Set<String> integerArguments = <String>{
    'digits',
    'digits_between',
    'max_bytes',
    'password',
  };

  @override
  String get name => 'invalid_validation_rule';

  @override
  String get description => 'Validation rule strings must parse.';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    forEachRuleString(unit, (literal, dsl) {
      if (literal.parent is ListLiteral && _onePattern.hasMatch(dsl)) {
        return;
      }
      final problem = problemIn(dsl);
      if (problem != null) {
        report(literal, problem);
      }
    });
  }

  // One `regex:/…/` of a list, whose `|` are the pattern's
  // (`RuleParser.parseValue` of `package:daravel`).
  static final RegExp _onePattern = RegExp(
    r'^\s*(?:not_)?regex:/(?:[^/\\]|\\.)*/[A-Za-z]*\s*$',
    dotAll: true,
  );

  /// Calls [found] with each string rule list of [unit] (`'required|email'`
  /// in a `rules()`/`validate()`/`Validator(...)` map, alone or in a list)
  /// and its text.
  static void forEachRuleString(
    CompilationUnit unit,
    void Function(Expression literal, String dsl) found,
  ) {
    void checkMap(Expression? expression) {
      if (expression is! SetOrMapLiteral) {
        return;
      }
      for (final element in expression.elements) {
        if (element is! MapLiteralEntry) {
          continue;
        }
        final value = element.value;
        final strings = value is ListLiteral
            ? value.elements.whereType<Expression>()
            : [value];
        for (final literal in strings) {
          final dsl = _literalText(literal);
          if (dsl != null) {
            found(literal, dsl);
          }
        }
      }
    }

    unit.accept(
      _Visitor(
        onMethod: (node) {
          final arguments = node.argumentList.arguments;
          switch (node.methodName.name) {
            case 'rules' || 'validate' when arguments.isNotEmpty:
              checkMap(arguments.first.argumentExpression);
            // Unresolved ASTs parse `Validator(data, {...})` as a call.
            case 'Validator' when arguments.length > 1:
              checkMap(arguments[1].argumentExpression);
          }
        },
        onCreation: (node) {
          final arguments = node.argumentList.arguments;
          if (node.constructorName.type.name.lexeme == 'Validator' &&
              arguments.length > 1) {
            checkMap(arguments[1].argumentExpression);
          }
        },
        onMethodDeclaration: (node) {
          if (node.name.lexeme != 'rules') {
            return;
          }
          switch (node.body) {
            case ExpressionFunctionBody(:final expression):
              checkMap(expression);
            case BlockFunctionBody(:final block):
              for (final statement in block.statements) {
                if (statement is ReturnStatement) {
                  checkMap(statement.expression);
                }
              }
            case EmptyFunctionBody() || NativeFunctionBody():
              break;
          }
        },
      ),
    );
  }

  /// The rule [written] most likely means, or null when none is near:
  /// letter case and separators do not count (`requiredIf`, `starts-with`),
  /// and one typing slip in three letters is forgiven.
  static String? _nearest(String written) {
    final wanted = _plain(written);
    // Longer than any rule by more than the slips forgiven.
    if (wanted.length < 2 || wanted.length > 40) {
      return null;
    }
    String? best;
    var least = max(1, wanted.length ~/ 3) + 1;
    for (final name in knownRules) {
      final distance = _distance(wanted, _plain(name));
      if (distance < least) {
        least = distance;
        best = name;
      }
    }
    return best;
  }

  static String _plain(String name) =>
      name.toLowerCase().replaceAll(RegExp('[_ -]'), '');

  /// Insertions, deletions, replacements and swaps of neighbours between
  /// [a] and [b].
  static int _distance(String a, String b) {
    var beforeLast = List<int>.filled(b.length + 1, 0);
    var last = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final row = List<int>.filled(b.length + 1, i);
      for (var j = 1; j <= b.length; j++) {
        final same = a[i - 1] == b[j - 1];
        row[j] = min(
          min(row[j - 1], last[j]) + 1,
          last[j - 1] + (same ? 0 : 1),
        );
        if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
          row[j] = min(row[j], beforeLast[j - 2] + 1);
        }
      }
      beforeLast = last;
      last = row;
    }
    return last[b.length];
  }

  /// The first problem in [dsl], or null when every segment parses.
  static String? problemIn(String dsl) {
    for (final raw in dsl.split('|')) {
      final segment = raw.trim();
      if (segment.isEmpty) {
        continue;
      }
      final colon = segment.indexOf(':');
      final rule = colon == -1 ? segment : segment.substring(0, colon);
      final parameters = colon == -1
          ? const <({String value, bool quoted})>[]
          : ruleParameters(segment.substring(colon + 1));
      // Nothing between two commas is no argument; `""` is one.
      final arguments = [
        for (final (:value, :quoted) in parameters)
          if (quoted || value.isNotEmpty) value,
      ];
      if (!knownRules.contains(rule)) {
        final meant = _nearest(rule);
        return 'Unknown validation rule "$rule" in "$dsl"'
            '${meant == null ? '' : ' (did you mean "$meant"?)'}.';
      }
      final needed = requiredArguments[rule] ?? 0;
      if (arguments.length < needed) {
        return 'Validation rule "$rule" needs $needed argument'
            '${needed == 1 ? '' : 's'} ("$rule:${List.filled(needed, '...').join(',')}") '
            'in "$dsl".';
      }
      final badNumber = numericArguments.contains(rule)
          ? arguments.where((a) => num.tryParse(a) == null)
          : integerArguments.contains(rule)
          ? arguments.where((a) => int.tryParse(a) == null)
          : const <String>[];
      if (badNumber.isNotEmpty) {
        return 'Validation rule "$rule" expects a number, got '
            '"${badNumber.first}" in "$dsl".';
      }
      // RuleParser counts every parameter, empty ones too.
      final parts = parameters.length;
      // The parts after unique's fourth or exists' second are column,value
      // where conditions; an odd count leaves a column without a value.
      final conditions = switch (rule) {
        'unique' => parts - 4,
        'exists' => parts - 2,
        _ => 0,
      };
      if (conditions > 0 && conditions.isOdd) {
        return 'The where conditions of $rule come in column,value pairs; '
            'one has no value in "$dsl".';
      }
      if (knownParameters[rule] case final known?) {
        for (final parameter in arguments) {
          if (!known.contains(parameter)) {
            return 'Validation rule "$rule" does not know the parameter '
                '"$parameter" (it knows ${known.join(', ')}) in "$dsl".';
          }
        }
      }
      if (rule == 'encoding' &&
          arguments.isNotEmpty &&
          !supportedEncodings.contains(
            arguments.first.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), ''),
          )) {
        return 'Validation rule "encoding:${arguments.first}" is not checked '
            'by Daravel (UTF-8, ASCII, ISO-8859-1) in "$dsl".';
      }
      if (rule == 'email') {
        for (final mode in arguments) {
          if (mode == 'spoof') {
            return 'Validation rule "email:spoof" needs ICU and is not '
                'checked by Daravel (it throws) in "$dsl".';
          }
          if (!emailModes.contains(mode)) {
            return 'Unknown email mode "$mode" (Laravel treats it as rfc; '
                'use ${emailModes.join(', ')}) in "$dsl".';
          }
        }
      }
    }
    return null;
  }

  /// The parameters of the rules that also go without one: any other is
  /// ignored, as in Laravel (`uuid` reads it as the version 0), so a
  /// misspelt one would go unseen.
  static const Map<String, Set<String>> knownParameters = {
    'alpha': {'ascii'},
    'alpha_num': {'ascii'},
    'alpha_dash': {'ascii'},
    'integer': {'strict'},
    'int': {'strict'},
    'numeric': {'strict'},
    'boolean': {'strict'},
    'bool': {'strict'},
    'distinct': {'strict', 'ignore_case'},
    'image': {'allow_svg'},
    'uuid': {'0', '1', '2', '3', '4', '5', '6', '7', '8', 'max'},
  };

  /// The `email:` modes `EmailRule` checks (kept equal, with `spoof`, by
  /// `packages/daravel/test/validation/rule_names_lint_test.dart`).
  static const Set<String> emailModes = {
    'rfc',
    'strict',
    'dns',
    'filter',
    'filter_unicode',
  };

  /// The encodings `EncodingRule` checks, normalized (kept equal by
  /// `packages/daravel/test/validation/rule_names_lint_test.dart`).
  static const Set<String> supportedEncodings = {
    'utf8',
    'ascii',
    'iso88591',
    'latin1',
  };

  static String? _literalText(Expression expression) => switch (expression) {
    SimpleStringLiteral(:final value) => value,
    AdjacentStrings(:final strings) =>
      strings.every((s) => s is SimpleStringLiteral)
          ? strings.map((s) => (s as SimpleStringLiteral).value).join()
          : null,
    _ => null,
  };
}

/// A query started inside `DB.transaction(() async { ... })` without
/// `await` runs after the transaction has finished, outside it (Daravel then
/// throws a StateError). `unawaited_futures` misses explicit `unawaited()`
/// and `.ignore()`, and projects may not enable it.
final class UnawaitedInDbTransaction extends LintRule {
  /// `unawaited_in_db_transaction`: a query not awaited runs outside the
  /// transaction.
  const UnawaitedInDbTransaction();

  /// Methods that only exist on the query builder, the ORM or a model.
  static const Set<String> queryMethods = <String>{
    'save',
    'insert',
    'insertGetId',
    'insertOrIgnore',
    'upsert',
    'statement',
    'unprepared',
    'forceDelete',
    'restore',
    'touch',
    'attach',
    'detach',
    'sync',
    'increment',
    'decrement',
    'create',
    'createMany',
    'firstOrCreate',
    'updateOrCreate',
    'transaction',
  };

  /// Common names that count only on a chain that starts like a query.
  static const Set<String> chainMethods = <String>{
    'get',
    'first',
    'firstOrFail',
    'find',
    'findOrFail',
    'pluck',
    'count',
    'exists',
    'delete',
    'update',
    'paginate',
    'sum',
    'avg',
    'min',
    'max',
  };

  @override
  String get name => 'unawaited_in_db_transaction';

  @override
  String get description =>
      'Queries inside DB.transaction must be awaited (or returned).';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    unit.accept(
      _Visitor(
        onMethod: (node) {
          if (node.methodName.name != 'transaction') {
            return;
          }
          for (final argument in node.argumentList.arguments) {
            final body = argument.argumentExpression;
            if (body is FunctionExpression) {
              body.body.accept(_TransactionBodyScanner(report));
            }
          }
        },
      ),
    );
  }

  /// Whether [expression] is a call chain that runs a query.
  static bool isQuery(Expression expression) {
    final names = <String>[];
    String? root;
    Expression? current = expression;
    while (current != null) {
      switch (current) {
        case MethodInvocation(:final methodName, :final target):
          names.add(methodName.name);
          current = target;
        case PropertyAccess(:final propertyName, :final target):
          names.add(propertyName.name);
          current = target;
        case PrefixedIdentifier(:final prefix, :final identifier):
          names.add(identifier.name);
          root = prefix.name;
          current = null;
        case SimpleIdentifier(:final name):
          root = name;
          current = null;
        case ParenthesizedExpression(:final expression):
          current = expression;
        default:
          current = null;
      }
    }
    if (names.any(queryMethods.contains)) {
      return true;
    }
    final startsLikeQuery =
        root == 'DB' ||
        names.any((n) => n == 'table' || n == 'query' || n.startsWith('where'));
    return startsLikeQuery && names.any(chainMethods.contains);
  }
}

/// Finds fire-and-forget queries in one transaction body. Nested closures
/// are skipped: callbacks such as `afterCommit(() => ...)` run later on
/// purpose, and nested transactions are checked on their own.
final class _TransactionBodyScanner extends RecursiveAstVisitor<void> {
  _TransactionBodyScanner(this.report);

  final void Function(AstNode node, String message) report;

  static const String _message =
      'Query is not awaited inside DB.transaction: it would run after the '
      'transaction finishes. Add `await` (or return it).';

  @override
  void visitFunctionExpression(FunctionExpression node) {}

  @override
  void visitExpressionStatement(ExpressionStatement node) {
    final expression = node.expression;
    if (expression is! AwaitExpression &&
        UnawaitedInDbTransaction.isQuery(expression)) {
      report(expression, _message);
      return;
    }
    super.visitExpressionStatement(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.target;
    final arguments = node.argumentList.arguments;
    final ignored =
        (target == null &&
            node.methodName.name == 'unawaited' &&
            arguments.length == 1 &&
            UnawaitedInDbTransaction.isQuery(
              arguments.single.argumentExpression,
            )) ||
        (node.methodName.name == 'ignore' &&
            target != null &&
            UnawaitedInDbTransaction.isQuery(target));
    if (ignored) {
      report(node, _message);
      return;
    }
    super.visitMethodInvocation(node);
  }
}

final class _Visitor extends RecursiveAstVisitor<void> {
  _Visitor({
    this.onMethod,
    this.onField,
    this.onTopLevel,
    this.onCreation,
    this.onMethodDeclaration,
  });

  final void Function(MethodInvocation node)? onMethod;
  final void Function(MethodDeclaration node)? onMethodDeclaration;
  final void Function(FieldDeclaration node)? onField;
  final void Function(TopLevelVariableDeclaration node)? onTopLevel;
  final void Function(InstanceCreationExpression node)? onCreation;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    onMethod?.call(node);
    super.visitMethodInvocation(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    onMethodDeclaration?.call(node);
    super.visitMethodDeclaration(node);
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    onField?.call(node);
    super.visitFieldDeclaration(node);
  }

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) {
    onTopLevel?.call(node);
    super.visitTopLevelVariableDeclaration(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    onCreation?.call(node);
    super.visitInstanceCreationExpression(node);
  }
}

/// `ScheduledTask.timezone('Asia/Jakarta')`: the zone name must exist in the
/// IANA database, or the application fails at boot.
final class InvalidTimezone extends LintRule {
  /// `invalid_timezone`: time zone names must exist.
  const InvalidTimezone();

  @override
  String get name => 'invalid_timezone';

  @override
  String get description => 'Scheduler zone names must be IANA zones.';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  static Map<String, String>? _zones;

  /// Known zone names by their lower-case form.
  static Map<String, String> get zones => _zones ??= () {
    tzdata.initializeTimeZones();
    return {
      for (final name in tz.timeZoneDatabase.locations.keys)
        name.toLowerCase(): name,
    };
  }();

  /// The problem with [zone], or `null` when it is a known zone.
  static String? problemIn(String zone) {
    final known = zones[zone.toLowerCase()];
    if (known == zone) {
      return null;
    }
    return known == null
        ? 'Unknown time zone "$zone"; use an IANA name such as '
              '"Asia/Jakarta" or "America/New_York".'
        : 'Unknown time zone "$zone"; did you mean "$known"?';
  }

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    unit.accept(
      _Visitor(
        onMethod: (node) {
          final arguments = node.argumentList.arguments;
          if (node.methodName.name != 'timezone' || arguments.length != 1) {
            return;
          }
          final argument = arguments.first.argumentExpression;
          final zone = InvalidValidationRule._literalText(argument);
          final problem = zone == null ? null : problemIn(zone);
          if (problem != null) {
            report(argument, problem);
          }
        },
      ),
    );
  }
}

/// An interpolated value inside an inline event handler of generated HTML:
/// `'<button onclick="join(\'${m.name}\')">'`, or the same with a
/// JavaScript template value (`\${m.name}`) in a page's script.
///
/// HTML escaping does not make this safe: the browser decodes the entities
/// in an attribute (`&#39;` back to `'`) before it parses the attribute as
/// JavaScript, so a quote in the value still ends the JS string and the
/// rest runs as code. Put the value in a `data-*` attribute, or keep it in
/// the script, and bind the handler with `addEventListener`.
///
/// Each string literal is read on its own: adjacent literals (`'a' 'b'`)
/// and concatenation are not joined, so an attribute split across a
/// literal boundary is not detected.
final class NoInlineJsInterpolation extends LintRule {
  /// `no_inline_js_interpolation`: no values in `on*=` attributes.
  const NoInlineJsInterpolation();

  @override
  String get name => 'no_inline_js_interpolation';

  @override
  String get description =>
      'No interpolated values inside inline on* event handler attributes.';

  @override
  bool appliesTo(String relativePath) => !relativePath.startsWith('lib/src/');

  /// What the finding says.
  static const String message =
      'Interpolated value inside an inline on* handler: the browser decodes '
      'HTML entities before it runs the attribute as JavaScript, so escaping '
      'does not stop a quote from breaking out. Put the value in a data-* '
      'attribute and bind the handler with addEventListener.';

  static final RegExp _handler = RegExp(r'''(?:^|[\s"'/])on[a-zA-Z]+\s*=\s*''');

  /// Stands in for a Dart interpolation in the reconstructed string value.
  static final String _hole = String.fromCharCode(0);

  @override
  void check(CompilationUnit unit, void Function(AstNode, String) report) {
    unit.accept(
      _StringValueVisitor((node, value, offsets) {
        for (final _ in findIn(value)) {
          report(node, message);
        }
      }),
    );
  }

  @override
  void checkAt(CompilationUnit unit, void Function(int, String) report) {
    unit.accept(
      _StringValueVisitor((node, value, offsets) {
        for (final index in findIn(value)) {
          report(offsets[index], message);
        }
      }),
    );
  }

  /// For each `on*=` attribute in [value] (a string's value, with [_hole]
  /// for each Dart interpolation) that holds an interpolated value, the
  /// index of its first one.
  static Iterable<int> findIn(String value) sync* {
    for (final match in _handler.allMatches(value)) {
      var start = match.end;
      int end;
      if (start < value.length &&
          (value[start] == '"' || value[start] == "'")) {
        final close = value.indexOf(value[start], start + 1);
        start++;
        end = close == -1 ? value.length : close;
      } else {
        end = start;
        while (end < value.length &&
            value[end].trim().isNotEmpty &&
            value[end] != '>') {
          end++;
        }
      }
      final attribute = value.substring(start, end);
      final hole = attribute.indexOf(_hole);
      final template = attribute.indexOf(r'${');
      final first = hole == -1
          ? template
          : template == -1
          ? hole
          : (hole < template ? hole : template);
      if (first != -1) {
        yield start + first;
      }
    }
  }
}

/// Calls [onString] with each string literal's value (escapes decoded, a
/// NUL for every interpolation) and the source offset of each character.
final class _StringValueVisitor extends RecursiveAstVisitor<void> {
  _StringValueVisitor(this.onString);

  final void Function(AstNode node, String value, List<int> offsets) onString;

  static const int _backslash = 0x5C;

  @override
  void visitSimpleStringLiteral(SimpleStringLiteral node) {
    final text = StringBuffer();
    final offsets = <int>[];
    _cook(
      node.literal,
      node.contentsOffset,
      node.contentsEnd,
      node.isRaw,
      text,
      offsets,
    );
    onString(node, text.toString(), offsets);
    super.visitSimpleStringLiteral(node);
  }

  @override
  void visitStringInterpolation(StringInterpolation node) {
    final text = StringBuffer();
    final offsets = <int>[];
    for (final element in node.elements) {
      switch (element) {
        case InterpolationString():
          _cook(
            element.contents,
            element.contentsOffset,
            element.contentsEnd,
            node.isRaw,
            text,
            offsets,
          );
        case InterpolationExpression():
          text.write(NoInlineJsInterpolation._hole);
          offsets.add(element.offset);
      }
    }
    onString(node, text.toString(), offsets);
    super.visitStringInterpolation(node);
  }

  /// Appends the value of [token]'s characters from [start] to [end]
  /// (source offsets) to [text], with each character's offset.
  static void _cook(
    Token token,
    int start,
    int end,
    bool raw,
    StringBuffer text,
    List<int> offsets,
  ) {
    final lexeme = token.lexeme;
    var i = start - token.offset;
    final stop = end - token.offset;
    while (i < stop) {
      final at = token.offset + i;
      final unit = lexeme.codeUnitAt(i);
      if (raw || unit != _backslash || i + 1 >= stop) {
        text.writeCharCode(unit);
        offsets.add(at);
        i++;
        continue;
      }
      final next = lexeme[i + 1];
      i += 2;
      int? code;
      switch (next) {
        case 'n':
          code = 0x0A;
        case 'r':
          code = 0x0D;
        case 't':
          code = 0x09;
        case 'b':
          code = 0x08;
        case 'f':
          code = 0x0C;
        case 'v':
          code = 0x0B;
        case 'x' when i + 2 <= stop:
          code = int.tryParse(lexeme.substring(i, i + 2), radix: 16);
          i += 2;
        case 'u' when i < stop && lexeme[i] == '{':
          final close = lexeme.indexOf('}', i);
          final digits = close == -1 ? '' : lexeme.substring(i + 1, close);
          code = int.tryParse(digits, radix: 16);
          i = close == -1 ? stop : close + 1;
        case 'u' when i + 4 <= stop:
          code = int.tryParse(lexeme.substring(i, i + 4), radix: 16);
          i += 4;
        default:
          code = next.codeUnitAt(0);
      }
      final char = code ?? 0xFFFD;
      text.writeCharCode(char);
      offsets.add(at);
      if (char > 0xFFFF) {
        offsets.add(at); // the surrogate pair's second unit
      }
    }
  }
}

/// Every built-in rule.
const List<LintRule> defaultRules = <LintRule>[
  NoDartMirrors(),
  NoPrintInApp(),
  NoMutableStaticInApp(),
  NoSqlStringInterpolation(),
  UnawaitedInDbTransaction(),
  InvalidValidationRule(),
  InvalidTimezone(),
  NoInlineJsInterpolation(),
];

/// Opt-in rules: not run unless enabled by name ([rulesWith]) or passed in
/// `rules:`.
const List<LintRule> optionalRules = <LintRule>[
  PreferSqlIdentifier(),
  StringValidationRule(),
];

/// [defaultRules] plus the [optionalRules] named in [enable]
/// (`['prefer_sql_identifier']`); an unknown name throws an [ArgumentError].
List<LintRule> rulesWith(Iterable<String> enable) {
  final byName = {for (final rule in optionalRules) rule.name: rule};
  return <LintRule>[
    ...defaultRules,
    for (final name in enable.toSet())
      byName[name] ??
          (throw ArgumentError.value(
            name,
            'enable',
            'Not an opt-in rule (${byName.keys.join(', ')})',
          )),
  ];
}

/// Lints Dart [source] whose project-relative path is [relativePath].
List<LintIssue> lintSource(
  String source,
  String relativePath, {
  List<LintRule> rules = defaultRules,
}) {
  final normalized = relativePath.replaceAll(r'\', '/');
  final parsed = parseString(
    content: source,
    path: normalized,
    throwIfDiagnostics: false,
  );
  final ignores = IgnoreComments(source, parsed.unit);
  final issues = <LintIssue>[];
  for (final rule in rules) {
    if (!rule.appliesTo(normalized)) {
      continue;
    }
    rule.checkAt(parsed.unit, (offset, message) {
      if (ignores.silences(offset, rule.name)) {
        return;
      }
      final location = parsed.lineInfo.getLocation(offset);
      issues.add(
        LintIssue(
          rule: rule.name,
          message: message,
          path: normalized,
          line: location.lineNumber,
          column: location.columnNumber,
        ),
      );
    });
  }
  return issues;
}

/// [source] (project-relative [relativePath]) with the fix of every
/// finding of [rules] that has one ([LintRule.fixFor]) applied, as
/// `dartisan lint --fix` writes it; `null` when there is nothing to fix.
/// A finding silenced with `// daravel-lint-ignore:` is left alone, as
/// [lintSource] leaves it unreported. Fixes are combined with
/// [LintFixMerger]; one left out because it overlapped another is taken in
/// the next pass, on the source the earlier fixes produced (at most
/// [passes]). `messages` holds each fix applied, `path:line: message`.
({String source, List<String> messages})? fixSource(
  String source,
  String relativePath, {
  List<LintRule> rules = defaultRules,
  int passes = 5,
}) {
  final normalized = relativePath.replaceAll(r'\', '/');
  final messages = <String>[];
  var current = source;
  for (var pass = 0; pass < passes; pass++) {
    final parsed = parseString(
      content: current,
      path: normalized,
      throwIfDiagnostics: false,
    );
    final ignores = IgnoreComments(current, parsed.unit);
    final merger = LintFixMerger();
    var taken = 0;
    for (final rule in rules) {
      if (!rule.appliesTo(normalized)) {
        continue;
      }
      rule.check(parsed.unit, (node, _) {
        if (ignores.silences(node.offset, rule.name)) {
          return;
        }
        final location = parsed.lineInfo.getLocation(node.offset);
        final fix = rule.fixFor(parsed.unit, node);
        if (fix != null && merger.add(fix) != null) {
          taken++;
          messages.add('$normalized:${location.lineNumber}: ${fix.message}');
        }
      });
    }
    if (taken == 0) {
      break;
    }
    current = LintFix('', merger.edits).apply(current);
  }
  return messages.isEmpty ? null : (source: current, messages: messages);
}

/// The project folders `dartisan lint` reads (and `--fix` writes).
const List<String> lintDirectories = <String>[
  'lib',
  'bin',
  'bootstrap',
  'routes',
  'database',
];

/// Lints every Dart file under [directories] of the project at [root], then
/// runs the registry check ([checkRegistries]) unless [registries] is
/// `false`. `lintProject(root, rules: config.rules, registries:
/// config.registries)` runs what the project's [lintConfig] enables.
List<LintIssue> lintProject(
  String root, {
  List<String> directories = lintDirectories,
  List<LintRule> rules = defaultRules,
  bool registries = true,
}) {
  final issues = <LintIssue>[];
  for (final directory in directories) {
    final dir = Directory(p.join(root, directory));
    if (!dir.existsSync()) {
      continue;
    }
    final files =
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      issues.addAll(
        lintSource(
          file.readAsStringSync(),
          p.relative(file.path, from: root),
          rules: rules,
        ),
      );
    }
  }
  return [...issues, if (registries) ...checkRegistries(root)];
}

/// Convention folder → registry file that must import every file in it.
const Map<String, String> registryConventions = <String, String>{
  'database/migrations': 'bootstrap/migrations.dart',
  'database/seeders': 'bootstrap/seeders.dart',
  'lib/app/jobs': 'bootstrap/jobs.dart',
  'lib/app/console/commands': 'bootstrap/commands.dart',
};

/// Convention folders checked only when their registry exists: projects
/// created before `bootstrap/models.dart` (1.3) have no model registry.
///
/// A folder `lib/app/<name>` of either map stands for every `<name>`
/// folder under `lib/app` ([appFolderFiles]): `lib/app/models/billing/`
/// and a module's `lib/app/billing/models/` too (#480). A file there is
/// registered when the registry imports its path (`package:app/app/billing/models/invoice.dart`
/// or `../lib/app/billing/models/invoice.dart`).
const Map<String, String> optionalRegistryConventions = <String, String>{
  'lib/app/models': 'bootstrap/models.dart',
};

/// A class declaration at the start of a line, with any modifiers.
final RegExp _declaresClass = RegExp(
  r'^(?:abstract\s+|base\s+|final\s+|interface\s+|sealed\s+|mixin\s+)*class\s',
  multiLine: true,
);

/// `registry_entry_missing`: classes in convention folders that no registry
/// imports (they would silently never run — ADR-002).
///
/// In [calledThrough] folders (seeders), a file also counts as registered
/// when a registered file of the same folder imports it, directly or
/// through others: a `DatabaseSeeder` that runs `CandidateSeeder` itself,
/// as Laravel's `$this->call()` does, needs only the root seeder in the
/// registry. Elsewhere an import is not enough: a job needs its
/// `JobDefinition` and a model its entry even when another one imports it.
List<LintIssue> checkRegistries(
  String root, {
  Map<String, String> conventions = registryConventions,
  Map<String, String> optional = optionalRegistryConventions,
  Set<String> calledThrough = const {'database/seeders'},
}) {
  final issues = <LintIssue>[];
  for (final entry in [
    ...conventions.entries,
    ...optional.entries.where((e) => File(p.join(root, e.value)).existsSync()),
  ]) {
    final registry = File(p.join(root, entry.value));
    // `lib/app/models` stands for every `models` folder under `lib/app`.
    final appFolder = RegExp(r'^lib/app/([^/]+)$').firstMatch(entry.key)?[1];
    final List<File> candidates;
    if (appFolder != null) {
      candidates = appFolderFiles(root, appFolder);
    } else {
      final dir = Directory(p.join(root, entry.key));
      if (!dir.existsSync()) {
        continue;
      }
      candidates = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();
    }
    final registered = registry.existsSync() ? registry.readAsStringSync() : '';
    // A file that declares no class (the models barrel, which only
    // exports) has nothing to register.
    final files = [
      for (final f in candidates)
        if (_declaresClass.hasMatch(f.readAsStringSync())) f,
    ];
    // What the registry must import: under lib/app the path from lib/
    // (`app/billing/models/invoice.dart`), elsewhere the file's name.
    String nameOf(File file) => appFolder == null
        ? p.basename(file.path)
        : p
              .relative(file.path, from: p.join(root, 'lib'))
              .replaceAll(r'\', '/');
    final sources = {for (final f in files) nameOf(f): f.readAsStringSync()};
    bool imports(String source, String name) =>
        RegExp('[\'"](?:\\./|[^\'"]*/)?${RegExp.escape(name)}[\'"]')
            .hasMatch(source);
    final reached = {
      for (final name in sources.keys)
        if (registered.contains('/$name\'') || registered.contains('/$name"'))
          name,
    };
    // Seeders a reached seeder imports run through it.
    final queue = calledThrough.contains(entry.key) ? [...reached] : <String>[];
    while (queue.isNotEmpty) {
      final source = sources[queue.removeLast()]!;
      for (final name in sources.keys) {
        if (!reached.contains(name) && imports(source, name)) {
          reached.add(name);
          queue.add(name);
        }
      }
    }
    // Two model files declaring one class: the registry and the barrel,
    // which import both, do not compile (#480).
    if (appFolder == 'models') {
      for (final MapEntry(key: className, value: twice)
          in duplicateModelClasses(files).entries) {
        final named = [
          for (final file in twice)
            p.relative(file.path, from: root).replaceAll(r'\', '/'),
        ];
        for (final path in named.skip(1)) {
          issues.add(
            LintIssue(
              rule: registryRuleName,
              message:
                  '$path declares the model $className, as ${named.first} '
                  'does; ${entry.value} and the models barrel import both, '
                  'so the name is ambiguous and the project does not '
                  'compile. Rename one of them.',
              path: path,
              line: 1,
              column: 1,
            ),
          );
        }
      }
    }
    for (final file in files) {
      final path = p.relative(file.path, from: root).replaceAll(r'\', '/');
      if (!reached.contains(nameOf(file))) {
        issues.add(
          LintIssue(
            rule: 'registry_entry_missing',
            message:
                '$path is not imported by ${entry.value}; '
                'it will never run. Add it to the registry (dartisan make:* does this).',
            path: path,
            line: 1,
            column: 1,
          ),
        );
      }
    }
  }
  return issues;
}
