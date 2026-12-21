// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/excel.md and this package's README by
// `dart run tool/docs/generate.dart`: they compile and run here, so the
// guide never shows code that does not work.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'support/xls_builder.dart';

// -- Models, with the members `make:model` and `model:sync` write that the
// -- examples use ------------------------------------------------------------

final class Classroom extends Model {
  static final ModelDefinition<Classroom> definition =
      ModelDefinition<Classroom>(
        table: 'classrooms',
        factory: Classroom.new,
        fillable: ['name'],
      );

  @override
  ModelDefinition<Classroom> get modelDefinition => Classroom.definition;

  static Future<Classroom> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);

  int get id => getAttr('id');
  String get name => getAttr('name');
}

final class Student extends Model {
  static final ModelDefinition<Student> definition = ModelDefinition<Student>(
    table: 'students',
    factory: Student.new,
    fillable: [
      'school_id',
      'classroom_id',
      'nisn',
      'name',
      'average_score',
      'created_at',
    ],
    casts: {'created_at': Cast.dateTime, 'updated_at': Cast.dateTime},
    relations: {
      'classroom': () => BelongsTo<Classroom>(
        () => Classroom.definition,
        foreignKey: 'classroom_id',
      ),
    },
  );

  @override
  ModelDefinition<Student> get modelDefinition => Student.definition;

  static ModelQuery<Student> query() => definition.query();
  static Future<Student> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static ModelQuery<Student> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);

  static const cols = (
    id: ModelColumn<Student, int>('id'),
    schoolId: ModelColumn<Student, int>('school_id'),
    nisn: ModelColumn<Student, String>('nisn'),
    name: ModelColumn<Student, String>('name'),
  );

  static const rels = (
    classroom: RelationToken<Student, Classroom>('classroom'),
  );

  String get nisn => getAttr('nisn');
  String get name => getAttr('name');
  double? get averageScore => getAttr<num?>('average_score')?.toDouble();
  DateTime? get createdAt => getAttr('created_at');
  Classroom? get classroom => related('classroom');
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_students';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('classrooms', (table) {
      table.id();
      table.string('name');
      table.timestamps();
    });
    await schema.create('students', (table) {
      table.id();
      table.integer('school_id');
      table.integer('classroom_id').nullable();
      table.string('nisn').unique();
      table.string('name');
      table.float('average_score').nullable();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('students');
    await schema.dropIfExists('classrooms');
  }
}

// -- Exports ------------------------------------------------------------------

// #region excel-export
final class StudentsExport
    implements FromQuery, WithHeadings, WithMapping, WithColumnFormatting {
  StudentsExport(this.schoolId);
  final int schoolId;

  @override
  Object query() =>
      Student.where(Student.cols.schoolId.eq(schoolId))
          .with_([Student.rels.classroom])
          .orderBy(Student.cols.name);

  @override
  List<Object?> headings() => [
    'NISN',
    'Name',
    'Class',
    'Average',
    'Registered',
  ];

  @override
  List<Object?> map(Object? row) {
    final student = row as Student;
    return [
      student.nisn,
      student.name.toUpperCase(),
      student.classroom?.name ?? '-',
      student.averageScore,
      student.createdAt, // a DateTime becomes an Excel date
    ];
  }

  @override
  Map<String, String> columnFormats() => {'D': NumberFormat.number00};
}
// #endregion excel-export

// #region excel-download
// routes/web.dart
void reportRoutes(Router router) {
  // A streamed download (the type follows the extension)
  router.get(
    '/reports/students.xlsx',
    (_) => Excel.download(StudentsExport(1), 'students-2026.xlsx'),
  );
}
// #endregion excel-download

// #region excel-styles
final class ReportCardExport
    implements FromCollection, WithStyles, WithMergeCells, WithColumnWidths {
  @override
  List<Object?> collection() => [
    ['Report card, term 1'],
    ['Subject', 'Score', 'Grade'],
    ['Mathematics', 91, 'A'],
    ['Physics', 78, 'B'],
  ];

  @override
  Map<Object, CellStyle> styles() => {
    1: const CellStyle(
      bold: true,
      fontSize: 14,
      horizontal: HorizontalAlignment.center,
    ),
    2: const CellStyle(bold: true, fill: 'DDEBF7'),
    'A2:C4': const CellStyle(border: BorderStyle.thin),
    'B': const CellStyle(horizontal: HorizontalAlignment.right),
  };

  @override
  List<String> mergeCells() => ['A1:C1'];

  @override
  Map<String, double> columnWidths() => {'A': 24, 'B:C': 10};
}
// #endregion excel-styles

Future<Uint8List> storeAndRead() async {
  // #region excel-store
  // A file on a disk, local or S3 (daravel_s3), streamed too
  await Excel.store(StudentsExport(1), 'reports/students.xlsx', disk: 's3');

  // Bytes or a stream
  final bytes = await Excel.raw(StudentsExport(1), ExcelType.csv);
  // #endregion excel-store
  return bytes;
}

// -- Imports ------------------------------------------------------------------

// #region excel-import
final class StudentsImport
    with WithHeadingRow, SkipsEmptyRows
    implements ToModel, WithValidation, WithBatchInserts {
  StudentsImport(this.schoolId);
  final int schoolId;

  @override
  Model? model(Map<String, Object?> row) => Student.definition.newInstance({
    'school_id': schoolId,
    'nisn': '${row['nisn']}',
    'name': row['full_name'],
    'average_score': row['average'],
  });

  @override
  Map<String, Object> rules() => {
    'nisn': Rules.required().unique('students', 'nisn'),
    'full_name': Rules.required().string().max(150),
    'average': Rules.nullable().numeric().between(0, 100),
  };

  @override
  int get batchSize => 500;
}
// #endregion excel-import

// #region excel-import-route
// routes/web.dart
void importRoutes(Router router) {
  router.post('/students/import', (request) async {
    final data = await request.validate({
      // mimes reads the content: xls for a .xls workbook, csv for most
      // comma CSVs, txt for others (semicolons, tabs, two columns, under
      // three lines). extensions reads the name.
      'spreadsheet': Rules.required()
          .file()
          .mimes(['xlsx', 'xls', 'csv', 'txt'])
          .extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt']),
    });
    await Excel.import(StudentsImport(1), data.file('spreadsheet'));
    return {'message': 'Imported.'};
  });
}
// #endregion excel-import-route

// -- Queues -------------------------------------------------------------------

// #region excel-job
final class ExportStudents extends Job {
  const ExportStudents(this.schoolId);
  final int schoolId;

  factory ExportStudents.fromJson(Map<String, Object?> json) =>
      ExportStudents(json['school_id'] as int);

  @override
  String get jobName => 'export-students';

  @override
  Map<String, Object?> toJson() => {'school_id': schoolId};

  @override
  Duration get timeout => 30.minutes;

  @override
  Future<void> handle(JobContext ctx) => Excel.store(
    StudentsExport(schoolId),
    'reports/$schoolId.xlsx',
    disk: 's3',
  );
}
// #endregion excel-job

// -- The README -----------------------------------------------------------------

// #region readme-excel
final class ScoresExport implements FromQuery, WithHeadings, WithMapping {
  @override
  Object query() => Student.query().orderBy(Student.cols.name);

  @override
  List<Object?> headings() => ['NISN', 'Name', 'Average'];

  @override
  List<Object?> map(Object? row) {
    final student = row as Student;
    return [student.nisn, student.name, student.averageScore];
  }
}

// routes/web.dart
void webRoutes(Router router) {
  router.get(
    '/students.xlsx',
    (_) => Excel.download(ScoresExport(), 'students.xlsx'),
  );
  router.post('/students/import', (request) async {
    final data = await request.validate({
      'spreadsheet': Rules.required()
          .file()
          .mimes(['xlsx', 'xls', 'csv', 'txt'])
          .extensions(['xlsx', 'xls', 'csv', 'tsv', 'txt']),
    });
    await Excel.import(StudentsImport(1), data.file('spreadsheet'));
    return Response.noContent();
  });
}
// #endregion readme-excel

/// A sheet of [rows], as an upload's bytes.
final class _Sheet implements FromCollection {
  _Sheet(this.rows);
  final List<List<Object?>> rows;

  @override
  List<Object?> collection() => rows;
}

Future<Uint8List> xlsx(List<List<Object?>> rows) =>
    Excel.raw(_Sheet(rows), ExcelType.xlsx);

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  Application build(void Function(Router router) routes) =>
      Application.configure(basePath: dir.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': '${dir.path}/app.sqlite',
            'QUEUE_CONNECTION': 'sync',
          })
          .withLogLevel(LogLevel.critical)
          .withMigrations(const [CreateTables()])
          .withModels([Student.definition, Classroom.definition])
          .withJobs([
            const JobDefinition('export-students', ExportStudents.fromJson),
          ])
          .withRouting(apiPrefix: '', api: routes)
          .create();

  Future<void> start(void Function(Router router) routes) async {
    app = build(routes);
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  }

  setUp(
    () => dir = Directory.systemTemp.createTempSync('daravel_excel_guide_'),
  );

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// Two students of school 1 (one without a class) and one of school 2.
  Future<DateTime> seed() => app.run(() async {
    final registered = DateTime.utc(2026, 7, 14, 8, 30);
    final classroom = await Classroom.create({'name': 'XI IPA 1'});
    await Student.create({
      'school_id': 1,
      'classroom_id': classroom.id,
      'nisn': '0051234567',
      'name': 'Siti',
      'average_score': 88.5,
      'created_at': registered,
    });
    await Student.create({
      'school_id': 1,
      'nisn': '0051234568',
      'name': 'Budi',
      'average_score': 79,
      'created_at': registered,
    });
    await Student.create({
      'school_id': 2,
      'nisn': '0059999999',
      'name': 'Andi',
      'created_at': registered,
    });
    return registered;
  });

  List<Object?> values(Map<String, Object?> row) => row.values.toList();

  test('the export writes a school\'s students, mapped, by name', () async {
    await start(reportRoutes);
    final registered = await seed();
    final response = await client.get('/reports/students.xlsx');
    response
      ..assertOk()
      ..assertHeader('content-type', ExcelType.xlsx.contentType);
    expect(
      response.headers.first('content-disposition'),
      contains('students-2026.xlsx'),
    );
    final [rows] = await Excel.toArray(
      response.bodyBytes,
      type: ExcelType.xlsx,
    );
    expect(values(rows[0]), ['NISN', 'Name', 'Class', 'Average', 'Registered']);
    // Budi before Siti; Andi is of school 2. A student without a class
    // shows `-`, and the registration date is an Excel serial number.
    expect(values(rows[1]).take(4), ['0051234568', 'BUDI', '-', 79]);
    expect(values(rows[2]).take(4), ['0051234567', 'SITI', 'XI IPA 1', 88.5]);
    expect(rows, hasLength(3));
    expect(
      ExcelDate.toDateTime(values(rows[1])[4]! as num),
      DateTime.utc(
        registered.year,
        registered.month,
        registered.day,
        registered.hour,
        registered.minute,
      ),
    );
  });

  test('the report card is styled and merged', () async {
    final bytes = await Excel.raw(ReportCardExport(), ExcelType.xlsx);
    final zip = await ZipReader.open(RandomAccessSource.bytes(bytes));
    final sheet = await utf8.decodeStream(zip.read('xl/worksheets/sheet1.xml'));
    final styles = await utf8.decodeStream(zip.read('xl/styles.xml'));
    await zip.close();
    expect(sheet, contains('<mergeCell ref="A1:C1"/>'));
    expect(
      sheet,
      contains('<col min="1" max="1" width="24.0" customWidth="1"/>'),
    );
    expect(styles, contains('<b/><sz val="14"/>'));
    expect(styles, contains('<fgColor rgb="FFDDEBF7"/>'));
    expect(styles, contains('<left style="thin">'));
    final rows = (await Excel.toArray(bytes, type: ExcelType.xlsx)).single;
    expect(rows[2]['0'], 'Mathematics');
    expect(rows[2]['1'], 91);
  });

  test('store writes to a disk and raw returns the bytes', () async {
    await start((_) {});
    await seed();
    await app.run(() async {
      final s3 = Storage.fake('s3');
      final csv = utf8.decode(await storeAndRead());
      expect(await s3.exists('reports/students.xlsx'), isTrue);
      expect(csv, startsWith('"NISN","Name","Class","Average","Registered"'));
      expect(csv, contains('"0051234568","BUDI","-"'));
      expect(csv, isNot(contains('ANDI')));
    });
  });

  test('the job stores the export of its school', () async {
    await start((_) {});
    await seed();
    await app.run(() async {
      final s3 = Storage.fake('s3');
      // The sync queue runs the job through its JSON, as a worker would.
      await Queue.push(const ExportStudents(2));
      final [rows] = await Excel.toArray(
        await s3.getBytes('reports/2.xlsx'),
        type: ExcelType.xlsx,
      );
      expect(values(rows[1]).take(3), ['0059999999', 'ANDI', '-']);
      expect(const ExportStudents(2).timeout, 30.minutes);
    });
  });

  group('the import route', () {
    setUp(() => start(importRoutes));

    Future<TestResponse> upload(List<List<Object?>> rows) async => client.post(
      '/students/import',
      files: {
        'spreadsheet': UploadedFile.fromBytes(
          await xlsx(rows),
          name: 'students.xlsx',
        ),
      },
    );

    test('saves every row, keyed by its heading', () async {
      (await upload([
          ['NISN', 'Full Name', 'Average'],
          ['0051234567', 'Siti', 88.5],
          [null, null, null],
          ['0051234568', 'Budi', null],
        ]))
        ..assertOk()
        ..assertJson({'message': 'Imported.'});
      await app.run(() async {
        final students = await Student.query().orderBy(Student.cols.nisn).get();
        expect([for (final s in students) s.name], ['Siti', 'Budi']);
        expect([for (final s in students) s.averageScore], [88.5, null]);
        expect({for (final s in students) s.getAttr<int>('school_id')}, {1});
      });
    });

    test('answers 422 by row and saves nothing when a row fails', () async {
      final response = await upload([
        ['NISN', 'Full Name', 'Average'],
        ['0051234567', 'Siti', 88.5],
        ['0051234568', null, 120],
      ]);
      response
        ..assertStatus(422)
        ..assertJsonValidationErrors(['3.full_name', '3.average']);
      expect(response.json, {
        'message': 'The full name field is required. (and 1 more error)',
        'errors': {
          '3.full_name': ['The full name field is required.'],
          '3.average': ['The average field must be between 0 and 100.'],
        },
      });
      expect(await app.run(() => Student.query().count()), 0);
    });

    test('refuses a NISN that is already stored', () async {
      await upload([
        ['NISN', 'Full Name'],
        ['0051234567', 'Siti'],
      ]);
      (await upload([
        ['NISN', 'Full Name'],
        ['0051234567', 'Siti again'],
      ])).assertJsonValidationErrors(['2.nisn']);
    });

    test('accepts a two-column, two-line CSV upload, sniffed as txt', () async {
      (await client.post(
        '/students/import',
        files: {
          'spreadsheet': UploadedFile.fromBytes(
            utf8.encode('NISN,Full Name\n0051234567,Siti\n'),
            name: 'students.csv',
          ),
        },
      )).assertOk();
      expect(await app.run(() => Student.query().count()), 1);
    });

    test('takes a .xls workbook by its content, whatever its name', () async {
      final names = ['students.xls', 'students.xlsx'];
      for (var i = 0; i < names.length; i++) {
        final xls = xlsFile([
          (
            'Students',
            0,
            [
              label(0, 0, 'NISN'),
              label(0, 1, 'Full Name'),
              label(1, 0, '005123456$i'),
              label(1, 1, 'Siti'),
            ],
          ),
        ]);
        (await client.post(
          '/students/import',
          files: {'spreadsheet': UploadedFile.fromBytes(xls, name: names[i])},
        )).assertOk();
      }
      expect(await app.run(() => Student.query().count()), 2);
    });

    test('refuses an OLE2 file that is not a workbook', () async {
      final files = {
        // The OLE2 signature alone: no directory can be read.
        'application/x-ole-storage': Uint8List(512)
          ..setAll(0, [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]),
        // A Word document.
        'application/msword': compoundFile({
          'WordDocument': List.filled(64, 1),
          '\u0001CompObj': List.filled(16, 2),
        }),
        // A workbook saved with a password to open: an encrypted .xlsx.
        'application/encrypted': compoundFile({
          'EncryptionInfo': List.filled(64, 3),
          'EncryptedPackage': List.filled(64, 4),
        }),
      };
      for (final MapEntry(key: type, value: bytes) in files.entries) {
        for (final name in ['students.xls', 'students.xlsx', 'students.csv']) {
          final file = UploadedFile.fromBytes(bytes, name: name);
          expect(file.mimeType, type, reason: name);
          (await client.post(
            '/students/import',
            files: {'spreadsheet': file},
          )).assertJsonValidationErrors(['spreadsheet']);
        }
      }
      expect(await app.run(() => Student.query().count()), 0);
    });

    test('refuses text named .md, and reads text named .xls', () async {
      final csv = utf8.encode('NISN,Full Name\n0051234567,Siti\n');
      (await client.post(
        '/students/import',
        files: {
          'spreadsheet': UploadedFile.fromBytes(csv, name: 'students.md'),
        },
      )).assertJsonValidationErrors(['spreadsheet']);
      // Text passes mimes as txt and extensions by its name, then fails
      // when read, since a .xls has to be an OLE2 file.
      final response = await client.post(
        '/students/import',
        files: {
          'spreadsheet': UploadedFile.fromBytes(csv, name: 'students.xls'),
        },
      );
      expect(response.status, 500);
      expect(await app.run(() => Student.query().count()), 0);
    });

    test('validates the upload first', () async {
      (await client.post(
        '/students/import',
        form: {},
      )).assertJsonValidationErrors(['spreadsheet']);
      (await client.post(
        '/students/import',
        files: {
          'spreadsheet': UploadedFile.fromBytes(
            utf8.encode('%PDF-1.4'),
            name: 'students.pdf',
          ),
        },
      )).assertJsonValidationErrors(['spreadsheet']);
    });

    test('takes a CSV that sniffs as csv or as txt', () async {
      final uploads = {
        'students.csv': (
          'NISN,Full Name,Average\n'
              '0051234567,Siti,88.5\n'
              '0051234568,"Budi, Jr.",\n',
          'csv',
        ),
        'semicolons.csv': (
          'NISN;Full Name;Average\n0051234569;Rina;90\n0051234570;Andi;\n',
          'txt',
        ),
        'tabs.tsv': ('NISN\tFull Name\tAverage\n0051234571\tDewi\t75\n', 'txt'),
      };
      for (final MapEntry(key: name, value: (content, sniffed))
          in uploads.entries) {
        final file = UploadedFile.fromBytes(utf8.encode(content), name: name);
        expect(file.extension, sniffed, reason: name);
        (await client.post('/students/import', files: {'spreadsheet': file}))
          ..assertOk()
          ..assertJson({'message': 'Imported.'});
      }
      final names = await app.run(
        () => Student.query().orderBy(Student.cols.nisn).pluck('name'),
      );
      expect(names, ['Siti', 'Budi, Jr.', 'Rina', 'Andi', 'Dewi']);
    });
  });

  test('the README routes download and import', () async {
    await start(webRoutes);
    await seed();
    final response = await client.get('/students.xlsx');
    response.assertOk();
    final [rows] = await Excel.toArray(
      response.bodyBytes,
      type: ExcelType.xlsx,
    );
    expect(
      [for (final row in rows) values(row)[1]],
      ['Name', 'Andi', 'Budi', 'Siti'],
    );
    (await client.post(
      '/students/import',
      files: {
        'spreadsheet': UploadedFile.fromBytes(
          await xlsx([
            ['NISN', 'Full Name'],
            ['0051111111', 'Rina'],
          ]),
          name: 'students.xlsx',
        ),
      },
    )).assertNoContent();
    expect(await app.run(() => Student.query().count()), 4);
  });
}
