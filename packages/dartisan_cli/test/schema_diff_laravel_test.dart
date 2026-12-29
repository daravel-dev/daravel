/// `schema:diff` as somebody before a cutover uses it: the database of a
/// Laravel 12 application, its tables by the SQL that Laravel's own grammars
/// write, against the migrations of the same tables here; then that database
/// changed step by step, each change to be said.
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

DatabaseManager manager(ConnectionConfig connection) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'main', connections: {'main': connection}),
  drivers: const {
    'mysql': MySqlDriver.fromConfig,
    'mariadb': MySqlDriver.fromConfig,
  },
);

/// The tables of the skeleton that the framework has no migration for, and
/// one with a bit of everything, as an application would write them here.
final class ShopTables extends Migration {
  const ShopTables(this.db);

  /// The database this runs in, for what the blueprint has no method for.
  final DatabaseManager db;

  @override
  String get name => '2026_01_01_000000_shop';

  @override
  Future<void> up(SchemaBuilder schema) async {
    final dialect = schema.grammar.dialect;
    final postgres = dialect == SqlDialect.postgres;
    await schema.create('users', (t) {
      t.id();
      t.string('name');
      t.string('email').unique();
      t.timestamp('email_verified_at').nullable();
      t.string('password');
      t.rememberToken();
      t.timestamps();
    });
    await schema.create('password_reset_tokens', (t) {
      t.string('email').primary();
      t.string('token');
      t.timestamp('created_at').nullable();
    });
    await schema.create('sessions', (t) {
      t.string('id').primary();
      t.unsignedBigInteger('user_id').nullable().index();
      t.string('ip_address', length: 45).nullable();
      t.text('user_agent').nullable();
      t.longText('payload');
      t.integer('last_activity').index();
    });
    await schema.create('products', (t) {
      t.id();
      t.foreignId('user_id').constrained().cascadeOnDelete();
      t.string('sku', length: 40).unique();
      t.char('country', length: 2).defaultTo('ID');
      t.enumeration('status', ['draft', 'live']).defaultTo('draft');
      t.unsignedInteger('stock').defaultTo(0);
      t.smallInteger('weight').defaultTo(-1);
      t.bigInteger('views').defaultTo(0);
      t.decimal('price', precision: 10).defaultTo(0);
      t.float('score').defaultTo(1.5);
      t.boolean('active').defaultTo(true);
      t.json('meta').nullable();
      t.uuid('ref');
      t.binary('photo').nullable();
      t.dateTime('sold_at', precision: 3).nullable();
      t.string('note').defaultTo('');
      final gross = t.decimal('gross', precision: 10).storedAs('price * 2');
      if (dialect == SqlDialect.mariadb) {
        // It takes no NOT NULL there.
        gross.nullable();
      }
      t.timestamps();
      t.softDeletes();
      t.index(['status', 'sold_at']);
    });
    if (postgres || dialect == SqlDialect.sqlite) {
      await db.statement(
        'create index products_live on products (views) '
        "where status = 'live'",
      );
      await db.statement(
        'create unique index products_lower on products (lower(sku))',
      );
    } else {
      await db.statement(
        "alter table products add flags set('new', 'sale') "
        "not null default 'new'",
      );
    }
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// What `php artisan migrate` runs on MySQL and MariaDB
/// (`MySqlGrammar::compileCreate`, `compileKey`, `compileForeign`).
List<String> laravelMySql({required bool mariadb}) {
  const options = " default character set utf8mb4 collate 'utf8mb4_unicode_ci'";
  final uuid = mariadb ? 'uuid' : 'char(36)';
  return [
    'create table `users` (`id` bigint unsigned not null auto_increment '
        'primary key, `name` varchar(255) not null, `email` varchar(255) not '
        'null, `email_verified_at` timestamp null, `password` varchar(255) '
        'not null, `remember_token` varchar(100) null, `created_at` '
        'timestamp null, `updated_at` timestamp null)$options',
    'alter table `users` add unique `users_email_unique`(`email`)',
    'create table `password_reset_tokens` (`email` varchar(255) not null, '
        '`token` varchar(255) not null, `created_at` timestamp null, primary '
        'key (`email`))$options',
    'create table `sessions` (`id` varchar(255) not null, `user_id` bigint '
        'unsigned null, `ip_address` varchar(45) null, `user_agent` text '
        'null, `payload` longtext not null, `last_activity` int not null, '
        'primary key (`id`))$options',
    'alter table `sessions` add index `sessions_user_id_index`(`user_id`)',
    'alter table `sessions` add index '
        '`sessions_last_activity_index`(`last_activity`)',
    'create table `cache` (`key` varchar(255) not null, `value` mediumtext '
        'not null, `expiration` bigint not null, primary key (`key`))$options',
    'alter table `cache` add index `cache_expiration_index`(`expiration`)',
    'create table `cache_locks` (`key` varchar(255) not null, `owner` '
        'varchar(255) not null, `expiration` bigint not null, primary key '
        '(`key`))$options',
    'alter table `cache_locks` add index '
        '`cache_locks_expiration_index`(`expiration`)',
    'create table `jobs` (`id` bigint unsigned not null auto_increment '
        'primary key, `queue` varchar(255) not null, `payload` longtext not '
        'null, `attempts` tinyint unsigned not null, `reserved_at` int '
        'unsigned null, `available_at` int unsigned not null, `created_at` '
        'int unsigned not null)$options',
    'alter table `jobs` add index `jobs_queue_index`(`queue`)',
    'create table `job_batches` (`id` varchar(255) not null, `name` '
        'varchar(255) not null, `total_jobs` int not null, `pending_jobs` '
        'int not null, `failed_jobs` int not null, `failed_job_ids` longtext '
        'not null, `options` mediumtext null, `cancelled_at` int null, '
        '`created_at` int not null, `finished_at` int null, primary key '
        '(`id`))$options',
    'create table `failed_jobs` (`id` bigint unsigned not null '
        'auto_increment primary key, `uuid` varchar(255) not null, '
        '`connection` text not null, `queue` text not null, `payload` '
        'longtext not null, `exception` longtext not null, `failed_at` '
        'timestamp not null default CURRENT_TIMESTAMP)$options',
    'alter table `failed_jobs` add unique '
        '`failed_jobs_uuid_unique`(`uuid`)',
    'create table `personal_access_tokens` (`id` bigint unsigned not null '
        'auto_increment primary key, `tokenable_type` varchar(255) not null, '
        '`tokenable_id` bigint unsigned not null, `name` text not null, '
        '`token` varchar(64) not null, `abilities` text null, `last_used_at` '
        'timestamp null, `expires_at` timestamp null, `created_at` timestamp '
        'null, `updated_at` timestamp null)$options',
    'alter table `personal_access_tokens` add index '
        '`personal_access_tokens_tokenable_type_tokenable_id_index`'
        '(`tokenable_type`, `tokenable_id`)',
    'alter table `personal_access_tokens` add unique '
        '`personal_access_tokens_token_unique`(`token`)',
    'alter table `personal_access_tokens` add index '
        '`personal_access_tokens_expires_at_index`(`expires_at`)',
    'create table `products` (`id` bigint unsigned not null auto_increment '
        'primary key, `user_id` bigint unsigned not null, `sku` varchar(40) '
        "not null, `country` char(2) not null default 'ID', `status` "
        "enum('draft', 'live') not null default 'draft', `stock` int "
        "unsigned not null default '0', `weight` smallint not null default "
        "'-1', `views` bigint not null default '0', `price` decimal(10, 2) "
        "not null default '0', `score` float(53) not null default '1.5', "
        "`active` tinyint(1) not null default '1', `meta` json null, `ref` "
        '$uuid not null, `photo` blob null, `sold_at` datetime(3) null, '
        "`note` varchar(255) not null default '', `gross` decimal(10, 2) as "
        '(price * 2) stored, `created_at` timestamp null, `updated_at` '
        'timestamp null, `deleted_at` timestamp null, `flags` '
        "set('new', 'sale') not null default 'new')$options",
    'alter table `products` add constraint `products_user_id_foreign` '
        'foreign key (`user_id`) references `users` (`id`) on delete cascade',
    'alter table `products` add unique `products_sku_unique`(`sku`)',
    'alter table `products` add index '
        '`products_status_sold_at_index`(`status`, `sold_at`)',
  ];
}

/// The same on PostgreSQL (`PostgresGrammar`).
const List<String> laravelPostgres = [
  'create table "users" ("id" bigserial not null primary key, "name" '
      'varchar(255) not null, "email" varchar(255) not null, '
      '"email_verified_at" timestamp(0) without time zone null, "password" '
      'varchar(255) not null, "remember_token" varchar(100) null, '
      '"created_at" timestamp(0) without time zone null, "updated_at" '
      'timestamp(0) without time zone null)',
  'alter table "users" add constraint "users_email_unique" unique ("email")',
  'create table "password_reset_tokens" ("email" varchar(255) not null, '
      '"token" varchar(255) not null, "created_at" timestamp(0) without time '
      'zone null)',
  'alter table "password_reset_tokens" add primary key ("email")',
  'create table "sessions" ("id" varchar(255) not null, "user_id" bigint '
      'null, "ip_address" varchar(45) null, "user_agent" text null, '
      '"payload" text not null, "last_activity" integer not null)',
  'alter table "sessions" add primary key ("id")',
  'create index "sessions_user_id_index" on "sessions" ("user_id")',
  'create index "sessions_last_activity_index" on "sessions" '
      '("last_activity")',
  'create table "cache" ("key" varchar(255) not null, "value" text not '
      'null, "expiration" bigint not null)',
  'alter table "cache" add primary key ("key")',
  'create index "cache_expiration_index" on "cache" ("expiration")',
  'create table "cache_locks" ("key" varchar(255) not null, "owner" '
      'varchar(255) not null, "expiration" bigint not null)',
  'alter table "cache_locks" add primary key ("key")',
  'create index "cache_locks_expiration_index" on "cache_locks" '
      '("expiration")',
  'create table "jobs" ("id" bigserial not null primary key, "queue" '
      'varchar(255) not null, "payload" text not null, "attempts" smallint '
      'not null, "reserved_at" integer null, "available_at" integer not '
      'null, "created_at" integer not null)',
  'create index "jobs_queue_index" on "jobs" ("queue")',
  'create table "job_batches" ("id" varchar(255) not null, "name" '
      'varchar(255) not null, "total_jobs" integer not null, "pending_jobs" '
      'integer not null, "failed_jobs" integer not null, "failed_job_ids" '
      'text not null, "options" text null, "cancelled_at" integer null, '
      '"created_at" integer not null, "finished_at" integer null)',
  'alter table "job_batches" add primary key ("id")',
  'create table "failed_jobs" ("id" bigserial not null primary key, "uuid" '
      'varchar(255) not null, "connection" text not null, "queue" text not '
      'null, "payload" text not null, "exception" text not null, '
      '"failed_at" timestamp(0) without time zone not null default '
      'CURRENT_TIMESTAMP)',
  'alter table "failed_jobs" add constraint "failed_jobs_uuid_unique" '
      'unique ("uuid")',
  'create table "personal_access_tokens" ("id" bigserial not null primary '
      'key, "tokenable_type" varchar(255) not null, "tokenable_id" bigint '
      'not null, "name" text not null, "token" varchar(64) not null, '
      '"abilities" text null, "last_used_at" timestamp(0) without time zone '
      'null, "expires_at" timestamp(0) without time zone null, "created_at" '
      'timestamp(0) without time zone null, "updated_at" timestamp(0) '
      'without time zone null)',
  'create index "personal_access_tokens_tokenable_type_tokenable_id_index" '
      'on "personal_access_tokens" ("tokenable_type", "tokenable_id")',
  'alter table "personal_access_tokens" add constraint '
      '"personal_access_tokens_token_unique" unique ("token")',
  'create index "personal_access_tokens_expires_at_index" on '
      '"personal_access_tokens" ("expires_at")',
  'create table "products" ("id" bigserial not null primary key, "user_id" '
      'bigint not null, "sku" varchar(40) not null, "country" char(2) not '
      "null default 'ID', \"status\" varchar(255) check (\"status\" in "
      "('draft', 'live')) not null default 'draft', \"stock\" integer not "
      "null default '0', \"weight\" smallint not null default '-1', "
      "\"views\" bigint not null default '0', \"price\" decimal(10, 2) not "
      "null default '0', \"score\" float(53) not null default '1.5', "
      "\"active\" boolean not null default '1', \"meta\" json null, \"ref\" "
      'uuid not null, "photo" bytea null, "sold_at" timestamp(3) without '
      "time zone null, \"note\" varchar(255) not null default '', \"gross\" "
      'decimal(10, 2) not null generated always as (price * 2) stored, '
      '"created_at" timestamp(0) without time zone null, "updated_at" '
      'timestamp(0) without time zone null, "deleted_at" timestamp(0) '
      'without time zone null)',
  'alter table "products" add constraint "products_user_id_foreign" foreign '
      'key ("user_id") references "users" ("id") on delete cascade',
  'alter table "products" add constraint "products_sku_unique" unique '
      '("sku")',
  'create index "products_status_sold_at_index" on "products" ("status", '
      '"sold_at")',
  "create index products_live on products (views) where status = 'live'",
  'create unique index products_lower on products (lower(sku))',
];

/// The same on SQLite (`SQLiteGrammar`), whose types have no length.
const List<String> laravelSqlite = [
  'create table "users" ("id" integer primary key autoincrement not null, '
      '"name" varchar not null, "email" varchar not null, '
      '"email_verified_at" datetime, "password" varchar not null, '
      '"remember_token" varchar, "created_at" datetime, "updated_at" '
      'datetime)',
  'create unique index "users_email_unique" on "users" ("email")',
  'create table "password_reset_tokens" ("email" varchar not null, "token" '
      'varchar not null, "created_at" datetime, primary key ("email"))',
  'create table "sessions" ("id" varchar not null, "user_id" integer, '
      '"ip_address" varchar, "user_agent" text, "payload" text not null, '
      '"last_activity" integer not null, primary key ("id"))',
  'create index "sessions_user_id_index" on "sessions" ("user_id")',
  'create index "sessions_last_activity_index" on "sessions" '
      '("last_activity")',
  'create table "cache" ("key" varchar not null, "value" text not null, '
      '"expiration" integer not null, primary key ("key"))',
  'create index "cache_expiration_index" on "cache" ("expiration")',
  'create table "cache_locks" ("key" varchar not null, "owner" varchar not '
      'null, "expiration" integer not null, primary key ("key"))',
  'create index "cache_locks_expiration_index" on "cache_locks" '
      '("expiration")',
  'create table "jobs" ("id" integer primary key autoincrement not null, '
      '"queue" varchar not null, "payload" text not null, "attempts" integer '
      'not null, "reserved_at" integer, "available_at" integer not null, '
      '"created_at" integer not null)',
  'create index "jobs_queue_index" on "jobs" ("queue")',
  'create table "job_batches" ("id" varchar not null, "name" varchar not '
      'null, "total_jobs" integer not null, "pending_jobs" integer not null, '
      '"failed_jobs" integer not null, "failed_job_ids" text not null, '
      '"options" text, "cancelled_at" integer, "created_at" integer not '
      'null, "finished_at" integer, primary key ("id"))',
  'create table "failed_jobs" ("id" integer primary key autoincrement not '
      'null, "uuid" varchar not null, "connection" text not null, "queue" '
      'text not null, "payload" text not null, "exception" text not null, '
      '"failed_at" datetime not null default CURRENT_TIMESTAMP)',
  'create unique index "failed_jobs_uuid_unique" on "failed_jobs" ("uuid")',
  'create table "personal_access_tokens" ("id" integer primary key '
      'autoincrement not null, "tokenable_type" varchar not null, '
      '"tokenable_id" integer not null, "name" text not null, "token" '
      'varchar not null, "abilities" text, "last_used_at" datetime, '
      '"expires_at" datetime, "created_at" datetime, "updated_at" datetime)',
  'create index "personal_access_tokens_tokenable_type_tokenable_id_index" '
      'on "personal_access_tokens" ("tokenable_type", "tokenable_id")',
  'create unique index "personal_access_tokens_token_unique" on '
      '"personal_access_tokens" ("token")',
  'create index "personal_access_tokens_expires_at_index" on '
      '"personal_access_tokens" ("expires_at")',
  'create table "products" ("id" integer primary key autoincrement not '
      'null, "user_id" integer not null, "sku" varchar not null, "country" '
      "varchar not null default 'ID', \"status\" varchar check (\"status\" "
      "in ('draft', 'live')) not null default 'draft', \"stock\" integer "
      "not null default '0', \"weight\" integer not null default '-1', "
      "\"views\" integer not null default '0', \"price\" numeric not null "
      "default '0', \"score\" float not null default '1.5', \"active\" "
      "tinyint(1) not null default '1', \"meta\" text, \"ref\" varchar not "
      'null, "photo" blob, "sold_at" datetime, "note" varchar not null '
      "default '', \"gross\" numeric as (price * 2) stored, \"created_at\" "
      'datetime, "updated_at" datetime, "deleted_at" datetime, foreign '
      'key("user_id") references "users"("id") on delete cascade)',
  'create unique index "products_sku_unique" on "products" ("sku")',
  'create index "products_status_sold_at_index" on "products" ("status", '
      '"sold_at")',
  "create index products_live on products (views) where status = 'live'",
  'create unique index products_lower on products (lower(sku))',
];

void main() {
  for (final (variable, label) in [
    (null, 'SQLite'),
    ('DARAVEL_TEST_PG', 'PostgreSQL'),
    ('DARAVEL_TEST_MYSQL', 'MySQL/MariaDB'),
  ]) {
    final sqlite = variable == null;
    final url = sqlite ? '' : Platform.environment[variable];
    group(label, () {
      late ConnectionConfig liveConfig;
      late DatabaseManager live;
      late DatabaseManager scratch;
      late bool mariadb;

      // For each test: some of them change that database.
      setUp(() async {
        var config = sqlite
            ? const ConnectionConfig(driver: 'sqlite', database: 'unused')
            : ConnectionConfig.fromUrl(url!);
        var server = manager(config);
        final version = sqlite
            ? 'SQLite'
            : (await server.select('SELECT VERSION() AS v')).single['v'];
        mariadb = '$version'.toLowerCase().contains('mariadb');
        if (mariadb) {
          // Laravel's connection of that name, with its own types (`uuid`).
          await server.closeAll();
          config = ConnectionConfig.fromUrl(
            url!.replaceFirst('mysql:', 'mariadb:'),
          );
          server = manager(config);
        }
        final (made, dropLive) = await temporaryDatabase(server, config);
        liveConfig = made;
        final (scratchConfig, dropScratch) = await temporaryDatabase(
          server,
          config,
        );
        live = manager(liveConfig);
        scratch = manager(scratchConfig);
        addTearDown(() async {
          await live.closeAll();
          await scratch.closeAll();
          await dropLive();
          await dropScratch();
          await server.closeAll();
        });
        for (final sql
            in sqlite
                ? laravelSqlite
                : variable == 'DARAVEL_TEST_PG'
                ? laravelPostgres
                : laravelMySql(mariadb: mariadb)) {
          await live.statement(sql);
        }
      });

      Future<Set<String>> differences({
        Set<String>? tables,
        DatabaseManager? target,
      }) async => {
        for (final d in await SchemaDiff(
          scratch: scratch,
          target: target ?? live,
          migrations: [
            // What the steps below do not look at is not built each time.
            if (tables == null) ...const [
              CreateCacheTable(),
              CreateJobsTable(),
              CreatePersonalAccessTokensTable(),
            ],
            ShopTables(scratch),
          ],
          tables: tables,
        ).run())
          // MariaDB still writes a display width: `int(11)`.
          '${d.table}${d.column == null ? '' : '.${d.column}'} '
                  '${d.kind.label}: ${d.expected} -> ${d.actual}'
              .replaceAllMapped(RegExp(r'(int)\(\d+\)'), (m) => m[1]!),
      };

      // Laravel's `cache` has bigInteger('expiration') since 12.x; `json` of
      // PostgreSQL is not the `jsonb` that a migration makes here.
      final postgres = variable == 'DARAVEL_TEST_PG';
      Set<String> known() => {
        if (!sqlite)
          for (final table in ['cache', 'cache_locks'])
            '$table.expiration type: ${postgres ? 'integer' : 'int'} -> bigint',
        if (postgres) 'products.meta type: jsonb -> json',
        // Laravel's `modifyNullable` leaves a generated column nullable but
        // on PostgreSQL; MariaDB has no other here either.
        if (!postgres && !mariadb) 'products.gross nullable: no -> yes',
      };

      test("a Laravel 12 application's tables: what is said is what "
          'differs', () async {
        expect(await differences(), known());
      });

      test('each change of that database is said, and nothing else', () async {
        const table = 'products';
        var before = await differences(tables: {table});
        Future<void> changed(String sql, Set<String> lines) async {
          await live.statement(sql);
          final after = await differences(tables: {table});
          expect(after.difference(before), lines, reason: sql);
          expect(before.difference(after), isEmpty, reason: sql);
          before = after;
        }

        const missing = '$table key missing:';
        const extra = '$table key not in migrations:';
        final int = sqlite
            ? 'INTEGER'
            : postgres
            ? 'integer'
            : 'int';
        for (final (sql, lines) in <(String, Set<String>)>[
          if (sqlite) ...[
            (
              'drop index products_live',
              {"$missing INDEX (views) where status = 'live' -> "},
            ),
            ('drop index products_lower', {'$missing UNIQUE (lower(sku)) -> '}),
            ('drop index products_sku_unique', {'$missing UNIQUE (sku) -> '}),
            (
              'create index products_sku_unique on products (sku desc)',
              {'$extra  -> INDEX (sku DESC)'},
            ),
            (
              'drop index products_status_sold_at_index',
              {'$missing INDEX (status, sold_at) -> '},
            ),
          ] else if (postgres) ...[
            (
              'alter table products alter sku type varchar(60)',
              {
                '$table.sku type: character varying(40) -> '
                    'character varying(60)',
              },
            ),
            (
              'alter table products alter country type char(3)',
              {'$table.country type: character(2) -> character(3)'},
            ),
            (
              'alter table products drop constraint products_status_check',
              {
                "$missing CHECK (((status)::text = ANY ((ARRAY['draft'::"
                    "character varying, 'live'::character varying])::text[]))) "
                    '-> ',
              },
            ),
            (
              'drop index products_live',
              {
                "$missing INDEX (views) WHERE ((status)::text = 'live'::text) "
                    '-> ',
              },
            ),
            (
              'create index products_live on products (views) '
                  "where status = 'draft'",
              {
                '$extra  -> INDEX (views) WHERE ((status)::text = '
                    "'draft'::text)",
              },
            ),
            (
              'drop index products_lower',
              {'$missing UNIQUE (lower((sku)::text)) -> '},
            ),
            (
              'create index products_note on products using hash (note)',
              {'$extra  -> INDEX hash (note)'},
            ),
            (
              'alter table products drop constraint products_sku_unique',
              {'$missing UNIQUE (sku) -> '},
            ),
            (
              'alter table products alter views type integer',
              {'$table.views type: bigint -> integer'},
            ),
            (
              'alter table products drop constraint products_user_id_foreign',
              {
                '$missing FOREIGN KEY (user_id) REFERENCES users(id) '
                    'ON DELETE CASCADE -> ',
              },
            ),
            (
              'alter table products add constraint products_user_id_foreign '
                  'foreign key (user_id) references users (id)',
              {'$extra  -> FOREIGN KEY (user_id) REFERENCES users(id)'},
            ),
            (
              'drop index products_status_sold_at_index',
              {'$missing INDEX (status, sold_at) -> '},
            ),
            (
              'alter table products add tags text[]',
              {'$table.tags column not in migrations:  -> text[]'},
            ),
          ] else ...[
            (
              'alter table products modify sku varchar(60) not null',
              {'$table.sku type: varchar(40) -> varchar(60)'},
            ),
            (
              'alter table products modify stock int not null default 0',
              {'$table.stock type: int unsigned -> int'},
            ),
            (
              "alter table products modify status enum('draft', 'live', 'old') "
                  "not null default 'draft'",
              {
                "$table.status type: enum('draft','live') -> "
                    "enum('draft','live','old')",
              },
            ),
            (
              "alter table products modify flags set('new') not null default "
                  "'new'",
              {"$table.flags type: set('new','sale') -> set('new')"},
            ),
            (
              'alter table products drop index products_sku_unique',
              {'$missing UNIQUE (sku) -> '},
            ),
            (
              'alter table products add index products_sku_unique (sku)',
              {'$extra  -> INDEX (sku)'},
            ),
            (
              'alter table products add index products_note (note(10), '
                  'views desc)',
              {'$extra  -> INDEX (note(10), views DESC)'},
            ),
            (
              'alter table products add fulltext index products_text (note)',
              {'$extra  -> INDEX FULLTEXT (note)'},
            ),
            (
              'alter table products drop foreign key products_user_id_foreign',
              {
                '$missing FOREIGN KEY (user_id) REFERENCES users (id) '
                    'ON DELETE CASCADE -> ',
              },
            ),
            (
              'alter table products add constraint products_user_id_foreign '
                  'foreign key (user_id) references users (id)',
              {'$extra  -> FOREIGN KEY (user_id) REFERENCES users (id)'},
            ),
            (
              'alter table products drop index products_status_sold_at_index',
              {'$missing INDEX (status, sold_at) -> '},
            ),
            (
              'alter table products add constraint positive check (price >= 0)',
              {'$extra  -> CHECK ${mariadb ? '(`price` >= 0)' : '((`price` >= 0))'}'},
            ),
            if (!mariadb)
              (
                'alter table products add index products_lower ((lower(sku)))',
                {'$extra  -> INDEX ((lower(`sku`)))'},
              ),
          ],
          if (!sqlite)
            (
              postgres
                  // PostgreSQL keeps the type of price, which gross reads.
                  ? 'alter table products alter gross type decimal(12, 2)'
                  : 'alter table products modify price decimal(12, 2) not null '
                        'default 0',
              {
                postgres
                    ? '$table.gross type: numeric(10,2) -> numeric(12,2)'
                    : '$table.price type: decimal(10,2) -> decimal(12,2)',
              },
            ),
          (
            'alter table products drop column weight',
            {
              '$table.weight column missing: '
                  '${sqlite ? 'INTEGER' : 'smallint'} -> ',
            },
          ),
          (
            'alter table products add legacy $int null',
            {'$table.legacy column not in migrations:  -> $int'},
          ),
        ]) {
          await changed(sql, lines);
        }
      }, timeout: const Timeout(Duration(minutes: 3)));

      test('a database that puts every name in quotes is no other', () async {
        await live.statement(
          'alter database "${liveConfig.database}" '
          'set quote_all_identifiers = on',
        );
        final quoting = manager(liveConfig);
        addTearDown(quoting.closeAll);
        expect(
          (await quoting.select('show quote_all_identifiers')).single.values,
          ['on'],
        );
        expect(
          await differences(tables: {'users', 'sessions'}, target: quoting),
          isEmpty,
        );
      }, skip: postgres ? null : 'PostgreSQL only');

      test('the primary key', () async {
        if (sqlite) {
          await live.statement('drop table password_reset_tokens');
        }
        await live.statement(
          sqlite
              ? 'create table password_reset_tokens (email varchar not null, '
                    'token varchar not null, created_at datetime)'
              : postgres
              ? 'alter table password_reset_tokens drop constraint '
                    'password_reset_tokens_pkey'
              : 'alter table password_reset_tokens drop primary key',
        );
        expect(await differences(tables: {'password_reset_tokens'}), {
          'password_reset_tokens key missing: PRIMARY KEY (email) -> ',
        });
      });
    }, skip: url == null ? '$variable not set' : false);
  }
}
