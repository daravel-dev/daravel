<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_lints

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_lints/README.id.md)

AST lint rules for [Daravel](https://pub.dev/packages/daravel) applications,
run by `dartisan lint` and in tests (they are not an IDE analyzer plugin).

| Rule | Catches |
| :-- | :-- |
| `no_dart_mirrors` | `dart:mirrors`, which AOT binaries cannot use |
| `no_print_in_app` | `print` in `lib/app` (use `Log`, which redacts and adds request context) |
| `no_mutable_static_in_app` | mutable statics and globals shared by every request |
| `no_sql_string_interpolation` | SQL built with interpolation or concatenation instead of bindings |
| `invalid_validation_rule` | unknown validation rules and missing arguments (`max` without a value) |
| `unawaited_in_db_transaction` | a query inside `DB.transaction` that is not awaited |
| `invalid_timezone` | a time zone name the scheduler does not know |
| `no_inline_js_interpolation` | a value interpolated into an inline `on*=` handler of generated HTML, where HTML escaping does not stop a quote from ending the JavaScript string (use a `data-*` attribute and `addEventListener`) |
| `registry_entry_missing` | migrations, jobs, policies, listeners or commands left out of `bootstrap/`, and a model class two model files declare (the registry would not compile) |

### Opt-in rules

These run only when a project enables them, under `diagnostics:` in its
`analysis_options.yaml`, read by `dartisan lint` and by `expectLintClean()`
from `daravel_test` (the editor plugin reads the `plugins:` form):

```yaml
daravel_lints:              # or plugins: daravel_lints_plugin:, with the plugin
  diagnostics:
    prefer_sql_identifier: true   # an opt-in rule on
    no_print_in_app: false        # a default rule off
```

When the project enables the plugin, its `plugins: daravel_lints_plugin:
diagnostics:` block is the one read (a `daravel_lints:` block next to it
is ignored, with a warning). As in the analyzer, a severity (`info`,
`warning`, `error`) or a list of names also turns a rule on; write
`false`, not `ignore`, to turn one off (the analysis server reads
`ignore` there as on, so `dartisan lint` refuses it). Only the project's
own file is read:
`include:` is not followed, and in a pub workspace the file is the one of
the package `dartisan` runs in. `dartisan lint --enable=<rule>` and
`--disable=<rule>` change one run, and its summary line names the opt-in
rules it ran. In code: `lintProject(root, rules: lintConfig(root).rules)`.

| Rule | Catches |
| :-- | :-- |
| `prefer_sql_identifier` | a column name passed to a query builder method (`where`, `orderBy`, `select`, `pluck`, ...) that is neither a string literal, a `const`, a choice between literals (`sort == 'name' ? 'name' : 'id'`) nor a `SqlIdentifier`. A name counts by the declaration in scope where it is used (a parameter, local, field or class constant), not by another one of the same name elsewhere in the file, and a property of an object (`body.sort`) is not a constant. A typed column is accepted (`Post.cols.userId`, a condition on it, and its name `Post.cols.userId.name`, which `whereIn`, `whereNull` and the other methods that take a `String` need) when `cols` is the class's `static const cols` that `dartisan model:sync` writes; a method on a typed column counts only as one of its conditions (`gte`, `startsWith`, ...). The editor plugin, which knows the types, trusts `SqlIdentifier`, `ModelColumn`, `ColumnPredicate` and `RawExpression` only as `package:daravel` declares them (or a subtype), not a class of the same name elsewhere; it also accepts a `ColumnPredicate` made elsewhere (a variable, a parameter, a helper's result), whose column is judged where it is made. `dartisan lint` reads one file at a time, without types: a `const`, `SqlIdentifier` or class declared in another file (an import, a `part` file, a superclass's field) does not count there, so a member of a variable counts only when the variable is declared with a class of the same file (`Options options` → `options.sort`), a `typedef` of `SqlIdentifier` is not seen, a class it cannot see is taken for a model by its UpperCamelCase name (`User.cols.email`, `models.User.cols.email`), and `raw(...)` counts as raw SQL on any receiver but a typed column. A query that starts at a model's static (`Region.where(sort)`, the passthrough `make:model` writes) is judged at the caller, the passthrough itself is not: a model is a class in a `models` folder under `lib/app` (`lib/app/models`, its subfolders, a module's `lib/app/billing/models`) that extends `Model`, directly or through a class of that folder (the editor plugin asks the resolved class) |
| `string_validation_rule` | a string rule list (`'required\|email\|max:255'`) where a `Rules` chain means the same (`Rules.required().email().max(255)`), which the editor completes and the compiler checks; the message names the chain. Not reported where no exact chain exists (`regex`, an unknown rule, a non-numeric `min`) |
| `string_column_name` | a column name written as a string in a model query (`User.query().where('email', x)`, `User.where(...)`) where the model's `cols` record holds that column, in a method that takes a typed column (`where`, `orWhere`, `orderBy`, `latest`, `pluck`, `select`, `count`, ...): the message names the token (`User.cols.email`). The rule reads the project's `models` folders under `lib/app` (`StringColumnName.forProject(root)`, which `LintConfig.rulesIn(root)` builds once the rule is enabled, in `dartisan lint` and `expectLintClean()`; the editor plugin reads only the models each file refers to, in the `models` folders under `lib/app` of its package, and rereads a model when it changes). Its fix writes the token (`(removes const)` when it drops the `const` of a `select([...])` list; not in a list typed `<String>`); `whereIn`, `whereNull` and the like take a `String` and are left alone |

`SqlIdentifier('users.id')` checks a name once, where it is made (plain
names joined by dots, else an `ArgumentError`), and the builder quotes it
as it quotes the same string. A list of allowed columns is still the
better check for a name that comes from a request: `SqlIdentifier` only
keeps odd characters out, any existing column still passes.

`string_validation_rule` also writes the chain for you:
`rule.fixFor(unit, node)` returns a `LintFix` (a message such as
`Write as Rules.required().email()` and its text edits), which the editor
plugin offers as a quick fix, for one finding or all in the file. The fix
is offered only where the chain compiles and means the same:
- one plain string literal (not interpolated, not adjacent strings);
- not in a list or map typed to hold strings, by its own type arguments
  (`<String>[...]`, `<String, String>{...}`) or by the declaration it
  initializes or returns from (a variable or field typed
  `Map<String, String>`, a method, getter or function declared to return
  one, such as a `rules()` override);
- in a `const` context only when removing the `const` of the enclosing
  list or map is enough, never in a `const` variable or a `const`
  constructor call. The message then ends in `(removes const)`: the other
  elements lose their constant context too, so `[Foo(), 'required']` makes
  a new `Foo` each time;
- not when the file's import of `package:daravel/daravel.dart` hides
  `Rules`. The import's prefix is used, and the import is added when
  missing.

Without resolution, the rule cannot see a type that reaches the literal
from elsewhere, such as a map passed to your own function's parameter
typed `Map<String, String>`. There the fix can produce code that does not
compile, and the editor shows the error at once.

`rule.fixesIn(unit)` returns every fix in a file, and `LintFixMerger`
combines them, making an edit two fixes share only once. `string_column_name`
also offers a fix (see the table); the other rules offer none
(`LintRule.fixFor` explains why for each). `fixSource(source, path,
rules: ...)` applies every fix in a file, leaving the findings
`// daravel-lint-ignore:` silences alone, as `dartisan lint --fix` does.

Suppress a finding with `// daravel-lint-ignore: <rule>` on the same line, on
the line above, or on the line above the statement that holds the finding
(a call `dart format` writes on several lines has its argument on a line
of its own):

```dart
// daravel-lint-ignore: no_sql_string_interpolation
await DB.statement(
  'ALTER TABLE `${c.table}` DROP COLUMN `${c.column}`, DROP INDEX `${c.index}`',
);
```

Above a statement the comment must be a `//` comment on a line of its own
that begins with `daravel-lint-ignore:`. A comment at the end of the
previous statement's last line does not silence the statement below it,
and that is where `dart format` moves a trailing comment when it splits a
statement, so put the comment above the statement. One exception remains,
as before: a finding on the very next line is still silenced, because that
is the older placement, the line above the finding.

The two older placements (the finding's own line and the line above it)
are looser than the new one. They read the whole line and accept the marker
anywhere on it: after other words, in a `///` comment or in a `/* */`
comment.

The statement is the nearest one: a comment above a method, an `if`, a
`for` or a call that takes a closure does not silence the statements in the
body. A closure with an expression body (`(x) => ...`) has no statement of
its own, so what it holds is silenced with the statement it stands in. A
finding in no statement (the initializer of a field or a top-level
variable, an expression body) takes the comment above its declaration.

```dart
import 'package:daravel_lints/daravel_lints.dart';

final issues = lintSource(source, 'lib/app/http/controllers/search.dart');
```

See [`example/main.dart`](example/main.dart).

## License and trademarks

MIT. "Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a
trademark of Google LLC. Daravel is an independent project, not affiliated
with or endorsed by either.
