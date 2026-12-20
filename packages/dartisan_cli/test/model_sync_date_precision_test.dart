import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

String _model(String extra) =>
    '''
final class Run extends Model {
  static final ModelDefinition<Run> definition = ModelDefinition<Run>(
    table: 'runs',
    factory: Run.new,
    $extra
  );
}
''';

const ColumnInfo _id = ColumnInfo(
  name: 'id',
  type: 'bigint',
  nullable: false,
  primary: true,
  autoIncrement: true,
);

List<String> _warnings(
  String extra,
  List<ColumnInfo> columns,
  SqlDialect dialect,
) => planAccessors(
  ModelSource.parse(_model(extra))!,
  [_id, ...columns],
  dialect: dialect,
).warnings.where((w) => w.contains('fractions of a second')).toList();

/// `model:sync` and a date column with fractional seconds (#839): the model
/// writes whole seconds unless its `dateFormat` has `.v` or `.u`.
void main() {
  test('ModelSource reads dateFormat', () {
    expect(
      ModelSource.parse(_model("dateFormat: 'Y-m-d H:i:s.v',"))!.dateFormat,
      'Y-m-d H:i:s.v',
    );
    expect(ModelSource.parse(_model(''))!.dateFormat, isNull);
  });

  test('a column with a precision and no fraction in dateFormat warns', () {
    expect(
      _warnings('', const [
        ColumnInfo(name: 'run_at', type: 'datetime(3)', nullable: true),
        ColumnInfo(name: 'plain_at', type: 'timestamp', nullable: true),
        ColumnInfo(name: 'at_zero', type: 'datetime(0)', nullable: true),
        ColumnInfo(name: 'clock', type: 'time(3)', nullable: true),
        ColumnInfo(name: 'micro_at', type: 'timestamp(6)', nullable: true),
      ], SqlDialect.mysql),
      [
        'Column [run_at] keeps fractions of a second (datetime(3)), which '
            'the model writes in whole seconds: give it '
            "ModelDefinition(dateFormat: 'Y-m-d H:i:s.v').",
        'Column [clock] keeps fractions of a second (time(3)): no date '
            'cast writes a time, so give it the fraction as text '
            "('10:00:00.123').",
        'Column [micro_at] keeps fractions of a second (timestamp(6)), which '
            'the model writes in whole seconds: give it '
            "ModelDefinition(dateFormat: 'Y-m-d H:i:s.u').",
      ],
    );
    expect(
      _warnings("dateFormat: 'Y-m-d H:i:s',", const [
        ColumnInfo(
          name: 'run_at',
          type: 'timestamp(3) without time zone',
          nullable: true,
        ),
        ColumnInfo(
          name: 'zoned_at',
          type: 'timestamp(6) with time zone',
          nullable: true,
        ),
        ColumnInfo(
          name: 'plain_at',
          type: 'timestamp(0) without time zone',
          nullable: true,
        ),
      ], SqlDialect.postgres),
      hasLength(2),
    );
  });

  test('PostgreSQL without a typmod keeps 6 digits', () {
    expect(
      _warnings('', const [
        ColumnInfo(
          name: 'run_at',
          type: 'timestamp without time zone',
          nullable: true,
        ),
        ColumnInfo(
          name: 'zoned_at',
          type: 'timestamp with time zone',
          nullable: true,
        ),
        ColumnInfo(name: 'day', type: 'date', nullable: true),
      ], SqlDialect.postgres),
      [
        'Column [run_at] keeps fractions of a second (timestamp without '
            'time zone), which the model writes in whole seconds: give it '
            "ModelDefinition(dateFormat: 'Y-m-d H:i:s.u').",
        'Column [zoned_at] keeps fractions of a second (timestamp with '
            'time zone), which the model writes in whole seconds: give it '
            "ModelDefinition(dateFormat: 'Y-m-d H:i:s.u').",
      ],
    );
    // On MySQL a bare timestamp keeps none.
    expect(
      _warnings('', const [
        ColumnInfo(name: 'run_at', type: 'timestamp', nullable: true),
      ], SqlDialect.mysql),
      isEmpty,
    );
  });

  test('a time column with a fraction warns whatever the dateFormat', () {
    const message =
        'Column [clock] keeps fractions of a second (time(3)): no date '
        'cast writes a time, so give it the fraction as text '
        "('10:00:00.123').";
    for (final format in ['', "dateFormat: 'Y-m-d H:i:s.v',"]) {
      expect(
        _warnings(format, const [
          ColumnInfo(name: 'clock', type: 'time(3)', nullable: true),
          ColumnInfo(name: 'whole', type: 'time', nullable: true),
        ], SqlDialect.mysql),
        [message],
      );
    }
    expect(
      _warnings('', const [
        ColumnInfo(
          name: 'clock',
          type: 'time without time zone',
          nullable: true,
        ),
      ], SqlDialect.postgres),
      hasLength(1),
    );
  });

  test('a dateFormat with .v or .u, or SQLite, does not', () {
    const columns = [
      ColumnInfo(name: 'run_at', type: 'datetime(3)', nullable: true),
    ];
    expect(
      _warnings("dateFormat: 'Y-m-d H:i:s.v',", columns, SqlDialect.mysql),
      isEmpty,
    );
    expect(
      _warnings("dateFormat: 'Y-m-d H:i:s.u',", columns, SqlDialect.mariadb),
      isEmpty,
    );
    expect(
      _warnings('', const [
        ColumnInfo(name: 'run_at', type: 'DATETIME', nullable: true),
      ], SqlDialect.sqlite),
      isEmpty,
    );
  });
}
