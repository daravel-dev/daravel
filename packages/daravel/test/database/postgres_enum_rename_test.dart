import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The statements of a rename of an `enumeration` column on PostgreSQL.
/// `postgres_enum_change_test.dart` has the server's side.
void main() {
  Future<List<String>> statements(
    void Function(Blueprint t) define, {
    Set<String> enumerations = const {'state'},
  }) async {
    final server = _Postgres(enumerations);
    await SchemaBuilder(server).table('orders', define);
    return server.statements;
  }

  test('its check gets the name of the new column, by which the next change '
      'knows it', () async {
    expect(
      await statements((t) {
        t.renameColumn('state', 'status');
        t.string('note').nullable();
      }),
      [
        'ALTER TABLE "orders" RENAME COLUMN "state" TO "status"',
        'ALTER TABLE "orders" RENAME CONSTRAINT "orders_state_check" '
            'TO "orders_status_check"',
        'ALTER TABLE "orders" ADD COLUMN "note" VARCHAR(255) NULL',
      ],
    );
  });

  test('also beside a column that is changed', () async {
    final all = await statements((t) {
      t.renameColumn('state', 'status');
      t.string('kind').change();
    });
    expect(all.take(2), [
      'ALTER TABLE "orders" RENAME COLUMN "state" TO "status"',
      'ALTER TABLE "orders" RENAME CONSTRAINT "orders_state_check" '
          'TO "orders_status_check"',
    ]);
  });

  test('the checks of a renamed table get its new name', () async {
    final server = _Postgres({'state', 'kind'});
    await SchemaBuilder(server).rename('orders', 'sales');
    expect(server.statements, [
      'ALTER TABLE "orders" RENAME TO "sales"',
      'ALTER TABLE "sales" RENAME CONSTRAINT "orders_state_check" '
          'TO "sales_state_check"',
      'ALTER TABLE "sales" RENAME CONSTRAINT "orders_kind_check" '
          'TO "sales_kind_check"',
    ]);
  });

  test('a check with a name of its own keeps it', () async {
    final server = _Postgres({'state'}, name: 'known_states');
    await SchemaBuilder(server).rename('orders', 'sales');
    expect(server.statements, ['ALTER TABLE "orders" RENAME TO "sales"']);
  });

  test('a column without one is only renamed', () async {
    expect(await statements((t) => t.renameColumn('note', 'remark')), [
      'ALTER TABLE "orders" RENAME COLUMN "note" TO "remark"',
    ]);
  });
}

/// Answers for the table `orders`, whose columns [enumerations] have a check
/// each, and keeps the statements it gets.
final class _Postgres implements QueryExecutor {
  _Postgres(this.enumerations, {this.name});

  final String? name;

  final Set<String> enumerations;
  final statements = <String>[];

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => [
    for (final column in enumerations)
      if (bindings.length == 1 || bindings[1] == column)
        {
          'name': name ?? 'orders_${column}_check',
          'col': column,
          'definition':
              "CHECK ((($column)::text = ANY ((ARRAY['new'::character "
              "varying, 'paid'::character varying])::text[])))",
        },
  ];

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    statements.add(sql);
    return 0;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}
