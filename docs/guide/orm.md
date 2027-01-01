# ORM

Models follow Eloquent's API. Because Dart has no magic properties, each
model has a static `ModelDefinition` that describes its table, attributes
and relations; [Database](database.md) shows a complete model and the query
builder.

## Definition

```dart
final class User extends Model {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
    hidden: ['password', 'remember_token'],
    casts: {'email_verified_at': Cast.dateTime, 'settings': Cast.json},
    softDeletes: true,
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'user_id'),
      'roles': () => BelongsToMany<Role>(
        () => Role.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'role_id',
      ),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}
```

The static is `definition` and the instance getter `modelDefinition`
because Dart forbids a static and an instance member with the same name.
Keep the explicit `ModelDefinition<User>` type and write relations as
functions: models that refer to each other would otherwise form an
inference cycle.

Other options: `primaryKey`, `keyType` (auto-increment, UUID, ULID, string or `manualInt`, Laravel's
`$incrementing = false`),
`connection`, `guarded`, `visible`, `appends`, `timestamps` and the
`createdAt` / `updatedAt` / `deletedAt` column names, `perPage`, `touches`,
`withRelations` (Eloquent's `$with`) and `morphClass` (the Laravel class
name stored in polymorphic columns, `App\Models\User` by default). Two
models whose `withRelations` name each other load until the same rows come
back, where Laravel goes on without end; those last copies have the relation
not loaded. Name one way of such a pair there and load the other with `with_`:
where several relations lead back to where they came from (`children` and
`parent` of one model, or users, posts and comments that all name each
other), each is followed again inside the others, and one `find()` can take
thousands of queries. With
`timestamps`, an insert stamps `createdAt` and `updatedAt` unless the
model set them, as Laravel does: one set to `null` stays `null`.

### UUIDs and ULIDs

`keyType: .uuid` or `.ulid` gives a new model its key. `uniqueIds` does the
same for columns besides the key, as `uniqueIds()` of Laravel's `HasUuids` and
`HasUlids`: an integer key for the joins, and an id for the outside that does
not tell how many rows there are.

```dart
static final ModelDefinition<Order> definition = ModelDefinition<Order>(
  table: 'orders',
  factory: Order.new,
  uniqueIds: {'public_id': .uuid}, // the key stays an integer
);
```

- Whatever saves a new model fills them: `save`, `create`, `firstOrCreate`,
  `updateOrCreate`, a relation's `create` and factories. One that is set
  already is kept, `null` and an empty text are not. A `creating` observer sees
  them, and a `.uuid` or `.ulid` key. They need not be in `fillable`.
- `replicate` leaves them out, so the copy gets its own.
- `insert` and `upsert` of `DB.table` know no model and add none, as Laravel's
  `insert`. Eloquent's `upsert` adds them: here, put `Str.uuid()` in the rows,
  and leave the column out of those to update.
- A route that binds such a column (`/orders/{order:public_id}`), or a UUID or
  ULID key, answers 404 for a value that is not one, without asking the
  database.
- The UUIDs are random ones (version 4), as `HasVersion4Uuids` gives them;
  those of `HasUuids` in Laravel 12 are version 7, which begin with the time.
  Both fit one column.
- The ULIDs are in lower case, as those of `HasUlids`; `Str.ulid()` gives upper
  case, as `Str::ulid()`. Before 1.36 a `.ulid` key was in upper case. Such rows
  are found by their id as before. A database that compares bytes (SQLite,
  PostgreSQL with the `C` collation) sorts the lower-case ids after them: the
  order by age, unless a Laravel application wrote lower-case ids to the table
  before. Order that one by `created_at`.

### Mass assignment

`create`, `update` and `fill` write only what `fillable` lists (or all but
what `guarded` lists) and drop the rest, as in Laravel. In debug mode and in
tests (`APP_ENV=testing`) a warning in the log names what was dropped, once
per model and attribute. The way out depends on who sets the value:

- a request may set it: add it to `fillable`;
- only your code sets it (a role, an owner): assign it,
  `user['role'] = 'admin'`, or use `forceFill`.

`Model.preventSilentlyDiscardingAttributes = true` at boot throws a
`MassAssignmentException` instead.

### Generated columns

`generated:` lists the columns the database computes (`virtualAs` and
`storedAs` in a migration, see
[Generated columns](database.md#generated-columns)). The database refuses
a value for them, so saves leave them out of the insert and the update,
and `fill` (with `create` and `update`) ignores them, whatever `fillable`
and `guarded` say, without a `MassAssignmentException`. The model still
reads them from its rows, and a map of another model can be given whole:

```dart
static final ModelDefinition<Person> definition = ModelDefinition<Person>(
  table: 'people',
  factory: Person.new,
  fillable: ['first', 'last'],
  generated: Person.generatedColumns,
);

final copy = await Person.create(ada.toMap()..remove('id'));
```

`dartisan model:sync` writes `static const List<String> generatedColumns`
into the model from the table, and warns when the definition passes
another list or none. Names compare in any letter case, and a key with the
table (`people.full_name`) or a JSON path (`meta->x`) names the column too.

A generated column is never dirty: `isDirty`, `getDirty`, `getChanges` and
`wasChanged` do not name it, and `replicate()` leaves it out. A value set
on the model for one (`setAttr`, `forceFill`) is not written, and the save
drops it: the model keeps the value it read from the row, or none after an
insert. `refresh()` reads what the database computed. The model's
`increment` and `decrement` (as the column or in `extra`) and a model
query's bulk `update`, `increment` and `decrement` throw an
`ArgumentError` naming a generated column before anything is written,
also when it is written with the table (`people.full_name`) or a JSON path
(`meta->x`). The
query builder (`DB.table`) does not know the list.

## Attributes

Casts: `Cast.integer`, `decimal`, `boolean`, `string`, `dateTime`, `date`,
`json`, `Cast.enumeration(MyEnum.values)`, `Cast.custom(...)`, and
`Cast.encrypted` and `Cast.encryptedJson` ([Encrypted
attributes](#encrypted-attributes)).
`Cast.dateTimeIn('Asia/Makassar')` and `Cast.dateIn(...)` are for columns
without a zone that hold the wall clock of a zone, as a Laravel application
with that `app.timezone` writes them: see [Sharing a database with a
non-UTC Laravel app](database.md#sharing-a-database-with-a-non-utc-laravel-app).
`Cast.decimalString(2)` is Laravel's `decimal:2`: the string `"12.50"`,
rounded half up without going through a double. `Cast.decimal` reads a
`double`. `Cast.json` stores a map or list as JSON, keeps a string that is
JSON text as it is (`'[1,2]'`) and stores any other string as a JSON
string (`'hello'` as `"hello"`, as Laravel stores every string), so it
reads back. Laravel encodes every string, JSON text too; Daravel keeps
JSON text so a column read raw can be set back. Text that is JSON is
therefore read as JSON, a scalar too: `'123'`, `'true'`, `'null'` and
`'"x"'` read back as `123`, `true`, `null` and `x`. A string from a user
that must stay a string is encoded first: `jsonEncode(value)`. `accessors:` and `mutators:` replace Laravel's attribute methods,
and `dartisan model:sync` writes typed getters and setters from the table, so
`user.email` is a `String` checked by the compiler. The types follow the
database: on PostgreSQL a `timestamp` column is a `DateTime`, on SQLite and
MySQL it needs `Cast.dateTime`. The model's own `created_at`, `updated_at`
and, with soft deletes, `deleted_at` need no cast for that: their accessors
are `DateTime` on every database, as Laravel's `getDates()` gives them. A
`decimal` column without a cast is
`Object?`, because MySQL returns it as a string and SQLite as a number;
`Cast.decimalString(2)` makes it a `String` on every database.

`Cast.dateTime` and `Cast.date` write a `DateTime` in the column's format,
in UTC, and a date string as well, as Laravel's `setAttribute` does for a
date attribute: the ISO-8601 string `Model.toJson` gives
(`2024-01-03T17:15:24.000000Z`) and the SQL form are stored as
`2024-01-03 17:15:24` (`Cast.date` stores `2024-01-03`), so a client can
send back what it fetched. A fraction of a second is dropped, and an offset
is converted to UTC (`…T17:15:24+07:00` is stored as `10:15:24`), where
Laravel keeps the time as written. A string that is not such a date, or
names no real one (`tomorrow`, `2024-02-30`, an offset such as `+99:99`), is
written as it is and left to the database; Laravel parses more forms and
throws for the rest. This is the model's attributes (`create`, `fill`,
`update` on an instance): `ModelQuery.update(values)` writes the values it
is given.

When reading, both casts take a column's text without a zone (`2024-01-03
17:15:24`) as UTC, the zone they write in, and text with `Z` or an offset
as the instant it names. They read the forms Dart's `DateTime.parse` reads,
without the zone of the machine: under a `TZ` whose clocks skip an hour, a
time in that hour is read as written.

### Encrypted attributes

`Cast.encrypted` is Laravel's `encrypted` cast, and `Cast.encryptedJson` its
`encrypted:array`, `encrypted:json`, `encrypted:collection` and
`encrypted:object`, which all store the same. The column holds what
`Crypt.encryptString` writes, so a Laravel application with the same
`APP_KEY` reads it, and the other way round, in either `APP_CIPHER`:

```dart
casts: {'national_id': Cast.encrypted, 'medical': Cast.encryptedJson},
hidden: ['national_id', 'medical'],
```

- Make the column a `text`: 20 characters are stored as about 230, 1,000 as
  about 2,000. Null is stored as null.
- The model holds the encrypted text and decrypts it at each read of the
  attribute. A value that cannot be decrypted (another key, a column that held
  plain text before) throws a `DecryptException` there, not when the row is
  loaded; the attribute can still be set to a new value.
- `Cast.encrypted` takes a `String` or an `int`, and gives a `String` back. A
  `double` or a `bool` is an `ArgumentError`: Laravel stores its text, and
  `false` comes back as an empty one. `Cast.encryptedJson` keeps the type.
- A JSON path is set in the value the model holds, which is encrypted again
  whole, as in Laravel: `user['medical->blood'] = 'O'`, and the same in
  `fill` and `update`, when `fillable` lists the path itself, and in
  `increment`'s `extra`. Where the column holds a text or
  a number that is an `ArgumentError`, and on a model that was read without
  the column a `MissingAttributeException`.
- `increment` and `decrement` of the column are an `ArgumentError`, on a model
  and on its query: the database cannot add to an encrypted number. So is a
  JSON path into the column in `ModelQuery.update` and in the `extra` of its
  `increment`. Set the attribute and save.
- `toJson` decrypts too, and so do the changes an activity log records: keep
  the attribute in `hidden`, and out of the log.
- No `where` finds a value: the same text is encrypted to another one each
  time. So `firstOrCreate` and `updateOrCreate` that look for one make a new
  row each time. To look a row up, store a keyed hash of the value beside it. A
  unique index on the column does not help either.
- The casts are the model's. What goes past it is not encrypted:
  `ModelQuery.update(values)`, the `extra` columns of `ModelQuery.increment`
  and `decrement`, and `insert`, `update` and `upsert` of `DB.table`, write
  the plain text they are given, as in Laravel; give them
  `Cast.encrypted.set(value)`. `pluck` returns the encrypted text, where
  Laravel's decrypts it: `Cast.encrypted.get(value)` reads it.
- A log of queries holds the encrypted text of a model that was saved, and the
  plain one of a `where`.
- `isDirty` compares the decrypted values, so setting the same one again saves
  nothing. With `APP_PREVIOUS_KEYS` a value set again is saved, as in
  Laravel: that is how a row comes to the new key
  (`user['national_id'] = user['national_id']`, then `save`). The value read
  is decrypted with the old key until then.
- Encrypting is work of the isolate, for each value: some microseconds with
  the system's `libcrypto`, but about 0.2 ms for a short text and 2 ms for
  1,000 characters in `AES-256-CBC` where that is missing, as on Windows and
  macOS ([Encryption](auth.md#encryption)). It is not for files.

To encrypt columns with a key of their own, as `Model::encryptUsing` does,
bind another `StringEncrypter`:
`container.instance<StringEncrypter>(Encrypter.fromAppKey(key))` in a service
provider.

`attributes:` is Laravel's `$attributes`: default values every new model
starts with (`attributes: {'status': 'draft'}`, stored values before casts).
`create()` inserts them and the model reads them at once. A database
`DEFAULT` is not read back after an insert, so without them a non-null
accessor such as `String get status` throws on a freshly created model until
`refresh()` (Laravel gives `null` there). `model:sync` warns about such
columns.

`model.attributes`, `model.original` and `model.relations` are read-only
maps that stay as they were when returned, like the PHP array Laravel's
`getAttributes()` returns. Reading them copies nothing: the model shares
its map with them and copies it at its next write. A list, map or bytes
read from a loaded model is a copy, and so is a default read from a new
one, so edit it and set it back:

```dart
final meta = post.getAttr<Map<String, Object?>>('meta');
meta['views'] = 2;
post.setAttr('meta', meta); // without this, nothing is saved
await post.save();
```

Each read of a JSON or binary attribute copies the whole value, or decodes
its text, so read it once into a local variable before a loop. A default of
a narrower type, such as `<String, int>{}`, that is read by that type is the
definition's own object, since no copy has its type: set a new map instead
of editing it.

### Dirty state

`isDirty()`, `getDirty()` and `isClean()` compare an attribute with the
value read as Laravel's `originalIsEquivalent` does, so a value read in
another form is not a change:

- A date cast is compared as it writes the date: `2026-01-02T03:04:05Z`
  read and the same instant set are equal, within the second, or within
  the fraction the model's `dateFormat` writes. `created_at`, `updated_at`
  and, with soft deletes, `deleted_at` without a cast are compared as
  instants, to the microsecond when there is no `dateFormat`.
- `Cast.json` is compared decoded, as PHP arrays: `{"a": 1}` read and
  `{'a': 1}` set are equal, but keys in another order or `1.0` for `1` are
  a change, as in Laravel.
- `Cast.decimal` is compared within `4 * PHP_FLOAT_EPSILON` (for values
  below 1, within that part of the value), and `Cast.decimalString` at its
  scale (`1.5` read, `"1.50"` set).
- `Cast.integer`, `boolean`, `string` and `vector` compare what the cast
  reads (`1` read, `true` set).
- Without a cast, numbers compare by their text: `5` and `"5"` are equal,
  `"05"`, `" 5"` and `"5.0"` are not. `Cast.enumeration` and `Cast.custom`
  compare what they store in the same way. A text that the enum has no name
  for is an `ArgumentError` when it is set (a `ValueError` in Laravel), and
  reads as null in a row that holds it.
- A value the cast cannot read (`"soon"` in a date) is a change.

Since a cast compares what it reads or writes, as in Laravel, a stored
value with more in it than the cast keeps is equal to one without, and is
not rewritten: `Cast.integer` over a stored `5.5` equals `5`,
`Cast.decimalString(2)` over `1.501` equals `1.5`, and `Cast.date` over
`2026-01-02 10:00:00` equals any time of that day.

`getChanges()` and `wasChanged()` report the last update: a `save()` with
nothing dirty keeps them, and an insert leaves them empty on a new model,
so a `created` observer reads `attributes` (or `wasRecentlyCreated`).
As in Laravel's `finishSave()`, `save()` fires `created` or `updated`, then
`saved`, then touches the `touches` owners if it wrote something, and only
then syncs the original: those observers see `isDirty()` true for what the
save wrote and `original` as it was before. Only what the save wrote
becomes the original, so a value one of them sets stays dirty and the next
`save()` writes it. A `save()` inside an observer writes only what the row
does not hold yet. When an `updating` observer leaves nothing dirty,
nothing is written and `updated` does not fire.
`replicate()` copies the attributes but the key and the timestamps (and
`deleted_at` with soft deletes), and the loaded relations: the same
related models, in a map of the copy's own.

### Serialization

`hidden:` and `visible:` decide what `toJson` writes, as `$hidden` and
`$visible` do, and `appends:` adds accessors to it. One instance can differ
from its definition:

```dart
user.makeVisible(['password']); // shows a hidden attribute
user.makeHidden(['email']); // hides one
user.append(['label']); // adds the accessor `label`
users.makeVisible(['password']); // a ModelCollection: each of its models
```

As in Eloquent, `makeVisible` takes the names out of what is hidden, and adds
them to `visible:` only when the model has such a list: the other attributes
stay in the output. `makeHidden` wins over `visible:` and over `append`. The
last of `makeVisible` and `makeHidden` to name an attribute decides. A
relation is hidden or shown by the name it was loaded under (`blogPosts`),
not by its key in the output (`blog_posts`). Eloquent's `setVisible`,
`setHidden`, `mergeVisible`, `mergeHidden`, `makeVisibleIf` and
`makeHiddenIf` do not exist; `makeHidden` and `makeVisible` on a
`ModelCollection` are there, `append` on it is not.

`toJson` writes relation keys in snake_case, as Laravel: `tipeUjian` becomes
`tipe_ujian`. `Model.snakeAttributes = false` at boot keeps the declared names
for the whole application, and `snakeAttributes: false` on a
`ModelDefinition` for one model. A date column without a cast reaches JSON
as text, as PDO gives it (`2024-01-02 10:20:30`); cast columns and, on every
database and without a cast, the `created_at`, `updated_at` and
`deleted_at` the model writes are ISO-8601
(`2024-01-02T10:20:30.000000Z`).

A column of a type that only PostgreSQL has goes to JSON as the text that
`::text` shows, as PDO gives it: a `timetz`, an `interval`, a `bit`, an `xml`,
a range (`[1,5)`), a `point` (`(1,2)`) and the other shapes, a `tsvector`, an
enum made with `CREATE TYPE` and a `citext`. In Dart it is an object of
`package:postgres` (`IntRange`, `Point`, `UndecodedBytes`), unless the model
casts it: `Cast.string` reads the text, `EnumCast` the enum. Some have no text
of their own there, and an answer with one fails: a `money`, whose decimals
depend on the server's `lc_monetary`, an array of these types, a composite, and
an extension's type that is kept in bytes (`hstore`, `geometry`). Hide such a
column, or select its text: `selectRaw('price::text AS price')`.

A model that its own loaded relations lead back to (a post with its author, the
author with its posts) is written there with its attributes and appends, without
its relations, as in Laravel.

## Model registry

`bootstrap/models.dart` lists the application's models, the way the other
registries list migrations and jobs (Daravel discovers nothing by
reflection):

```dart
final List<ModelDefinition<Model>> models = [
  // <dartisan:entries>
  User.definition,
  Post.definition,
  // </dartisan:entries>
];
```

`createApp` passes it to `.withModels(models)`, and `dartisan make:model`
adds new models to it. `dartisan model:show Post [--json]` (Laravel 11's
`model:show`) prints the model's table, attributes with their type, cast,
fillable and hidden flags, and its relations; `dartisan mcp:serve` gives AI
agents the same data. Once the file exists, `dartisan lint` reports models
in `lib/app/models` that it leaves out.

Projects created before 1.3 can add the file by hand (copy the block above,
with one entry per model) and the `.withModels(models)` call; until then
everything else keeps working.

## Relations

`HasOne`, `HasMany`, `BelongsTo`, `BelongsToMany` (with `withPivot` and
`withTimestamps`), `HasManyThrough`, `HasOneThrough`, and the polymorphic `MorphOne`,
`MorphMany`, `MorphTo`, `MorphToMany` and `MorphedByMany`
(see [Polymorphic relations](#polymorphic-relations)).

A `HasManyThrough` or `HasOneThrough` leaves out what is reached through a
soft deleted model: the comments on a deleted post are not among those of
its author. `.withTrashedParents()` on the relation includes them, as in
Laravel; `withTrashed()` on the query is about the related model itself.

`foreignKey:` can be left out where Laravel guesses it: a `BelongsTo` uses
the relation name (`author` reads `author_id`, `coAuthor` reads
`co_author_id`), a `HasMany` or `HasOne` the parent's class name from its
`morphClass` (`user_id` on `App\Models\User`, `blog_post_id` on `BlogPost`).

The examples use what `dartisan model:sync` writes into each model (see
[Typed relation paths](#typed-relation-paths)): the `rels` and `cols`
records, where `User.rels.posts` stands for `'posts'` and
`where(Post.cols.published.eq(true))` for `where('published', true)`, with
the names and the value's type checked by the compiler, and a getter and a
loader per relation: `user.posts` (Laravel's `$user->posts`) is the loaded
`ModelCollection<Post>`, and `user.loadPosts()` loads it. The strings stay
accepted. Some methods take the relation's name only as a string:
`related`, `relatedQuery`, `loadMissing` and `relationLoaded` of a model,
`withWhereHas`, `whereHasMorph` with its `orWhere*` and `whereDoesntHave*` forms,
and the pivot methods (`attach`, `sync`, `detach`, `toggle`, `syncWithoutDetaching`,
`updateExistingPivot`).

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-relations -->
```dart
final users = await User.query()
    .with_([User.rels.posts, User.rels.roles]) // `with` is reserved in Dart
    .withCount(User.rels.posts)
    .whereHas(User.rels.posts, (q) => q.where(Post.cols.published.eq(true)))
    .paginate();

final user = users.items.first;
final posts = user.posts;
final drafts = await user
    .relatedQuery<Post>('posts')
    .where(Post.cols.published.eq(false))
    .get();

await user.attach('roles', [1, 2]);
await user.sync('roles', [2, 3]);
await user.detach('roles', [3]);
```
<!-- /include -->

What the query of a `hasMany`, `hasOne`, `morphMany` or `morphOne` relation
makes belongs to the parent, as in Laravel:
`user.relatedQuery<Post>('posts').create({'title': 'Hello'})` sets `user_id`,
and so do `make`, `firstOrNew`, `firstOrCreate`, `createOrFirst` and
`updateOrCreate`. A model made by the query of a `belongsToMany` is not
attached: `attach` it.

`attach`, `detach`, `sync`, `toggle` and `updateExistingPivot` take keys or
models. Of a model they use the column the pivot points at: the relation's
`relatedKey`, `id` unless you name another.

When two requests `sync` the same relation at once, the later one also
detaches what the other attached, if both had a row to detach in common. Two
that only attach do not see each other, as in Laravel, and neither does a
`sync` in a transaction that goes on seeing what it read first (`REPEATABLE
READ`, MySQL's default). Where only one of the two lists may remain, begin the
transaction around each `sync` by reading the parent with `lockForUpdate()`,
before anything else. On PostgreSQL that holds in `READ COMMITTED`, its default.

`load` and `loadMissing` load relations onto models you already have.
`loadMissing(['posts.comments'])` loads the comments of the posts that lack
them, also when the posts are there.
`Model.preventLazyLoading` turns an unloaded relation into an error, which
catches N+1 queries in tests.

`Model.automaticallyEagerLoad = true`, or `withRelationshipAutoloading()` on one
query, makes the models of a result load together: the first `load` or
`loadMissing` of a relation fetches it for all of them, and the models it
brings form a group of their own.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-autoload -->
```dart
Model.automaticallyEagerLoad = true;

final posts = await Post.all();
for (final post in posts) {
  await post.load(Post.rels.author); // One query for the whole loop.
}
```
<!-- /include -->

The first `load` on a model that a sibling already served reads nothing; the
next one reads again, as `load` always does. `load('author:name')` and
`load('author.team')` stay on the one model. `related` never queries, so
`preventLazyLoading` works as before.

### Eager loading specific columns

As in Laravel, `relation:column,column` reads only those columns of a
relation, at any depth, and as a map key next to a constraint:

```dart
await Post.query().with_(['user:id,name', 'comments:id,post_id,body']).get();
await User.query().with_(['posts:title', 'posts.comments:body']).get();
await Post.query().with_({
  'comments:id,post_id,body': (q) => q.latest().limit(5),
}).get();
```

Where Laravel leaves a relation empty when the selection forgets the key it
matches on (`with('user:name')`), Daravel adds it: the owner key of a
`BelongsTo`, the foreign key of a `HasMany`, the keys the next level of a
nested load reads (`posts.id` above), and the foreign keys a root
`select([...])` needs for its relations. The pivot columns of a
`BelongsToMany` and the intermediate key of a `HasManyThrough` stay
selected, and their columns are qualified, so `id` is never ambiguous.

### A limit per parent

A `limit` or `offset` inside an eager-load constraint applies to each
parent, as a limit does in Laravel 11: the example above loads the five
latest comments of every post, not five comments in total. (Laravel applies
an `offset` without a limit to the whole batch; Daravel applies it to each
parent too.) The related rows of each parent
are numbered with `ROW_NUMBER() OVER (PARTITION BY ...)` once the related
model's global scopes are applied, in the constraint's order, and each
parent keeps the rows past its offset up to its limit. Ties go by the
related model's primary key in the direction of the last order, ascending
when there is none or the last one is raw (`orderByRaw`); a grouped
constraint (`groupBy`) has no tiebreak. The number never reaches the
models: not their attributes, `toJson()` or dirty state.

```dart
// The second and third latest comments of every post.
await Post.query().with_({
  'comments': (q) => q.latest().offset(1).limit(2),
}).get();
```

This holds for every relation that loads many parents at once: `HasMany`,
`HasOne` (with `ofMany` too), `BelongsToMany` with its pivot,
`HasManyThrough`, `HasOneThrough`, `MorphMany`, `MorphOne`, `MorphToMany`
and `MorphedByMany`. Daravel also applies it to `BelongsTo` and `MorphTo`,
where Laravel applies the limit to the whole batch: their parents have at
most one model each, so `offset(1)` leaves them empty. A query that is not
an eager load, such as `post.relatedQuery('comments').limit(5)`, keeps its
plain `LIMIT`.

The rows are numbered over what the constraint selects, so an order by an
alias of the selection (`selectRaw('points * 10 AS weight')`, or
`points * 10 weight` without `AS`, or a `withCount` column) ranks the value
the model receives, computed once. A bare column name is read from the
related table: order by a pivot or intermediate column by its qualified
name (`role_user.created_at`). An order the selection does not hold (a
column left out of it, `orderByRaw`) is selected too, under a name starting
with `__daravel_`, and dropped from the rows. A raw order may name an alias
on its own (`orderByRaw('score DESC')`), as PostgreSQL allows; one that uses
an alias inside an expression (`score * 2`) is refused, since the alias
cannot be read where the expression is selected. Daravel reserves that
prefix: a constraint with a limit that selects such a name is refused.

A `DISTINCT` constraint is made distinct first, so it orders only by what
it selects, by column or by alias (`role_user.created_at` reads the
`pivot_created_at` it selects); any other order, such as a raw
expression, is refused. It breaks ties by the primary key only when it selects the key,
under any alias: without it, tied rows of a parent come in no set order.
The columns the relation matches its rows on (the parent key, the pivot and
intermediate keys) are selected again after the related model's global
scopes run, even when a scope replaces the selection. A union or a row lock
in a constraint with a limit is refused with an `UnsupportedError`.

It needs window functions: PostgreSQL, MySQL 8.0.2, MariaDB 10.2 or SQLite
3.25 and later. On an older server the eager load throws an
`UnsupportedError` before the query runs, instead of returning some of
the rows. The server version is read once per database driver, so a
failover to an older server behind the same driver is not checked again;
a load inside a transaction reads it on the transaction's connection.

### Nested existence queries

`whereHas`, `orWhereHas`, `has`, `whereDoesntHave`, `orWhereDoesntHave`,
`doesntHave` and `withWhereHas` accept nested relations, at any depth. Each
level becomes an `EXISTS` inside the previous one, the constraint applies to
the last, and soft deletes and global scopes apply at every level:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-nested-where-has -->
```dart
// Users with at least one approved comment on one of their posts.
final users = await User.query()
    .whereHas(
      User.rels.posts.comments,
      (q) => q.where(Comment.cols.approved.eq(true)),
    )
    .get();
```
<!-- /include -->

The constraint comes after the condition that ties the related row to its
parent, in parentheses when it holds an `OR`, as Laravel's `callScope` puts
it: `whereHas('posts', (q) => q.where(a).orWhere(b))` reads `EXISTS (...
WHERE posts.user_id = users.id AND (a OR b))`, and the related model's
scopes follow. The constraints of `whereHasMorph`, `withCount` and the
other aggregates are grouped the same way. Two cases are stricter than in
Laravel, so the tie to the parent holds for them too: a constraint that
starts with `orWhere` is still joined with `AND` (Laravel joins it with
`OR`), and a constraint that ends in a local scope (`q.where(a).orWhere(b)
.scope('published')`) is grouped as a whole. An `OR` inside raw SQL in a
constraint (`q.whereRaw('a = ? OR b = ?')`) cannot be seen, and the tie to
the parent then holds for its first branch only: write it in parentheses.

An eager load constraint (`with_({'posts': (q) => ...})`) is grouped too.
Laravel does not group it: an `OR` there gets past the relation's own key
and morph type, so a user can be given the comments of a post with its id.
The conditions added to `relatedQuery` are not grouped by themselves, as in
Laravel: an `OR` there is held only by the related model's global scopes and
soft deletes, which still hold for every branch. Put such an `OR` in a group,
`q.where((QueryBuilder g) => g.where(a).orWhere(b))`, to keep it to the
parent's rows.

A relation to the same model (`Category` with `parent` and `children`, users
following users) works too: the inner table gets an alias, as Laravel's
`laravel_reserved_N`, so `whereHas('children')` compares a child with its
outer parent rather than with itself.

### Typed relation paths

`dartisan model:sync` writes a `rels` record into each model
(`User.rels.posts`, a `RelationToken<User, Post>`) and, after the class, a
`<Model>RelationPath` extension with one getter per relation. A path then
reads like the string it stands for, with the editor offering the relations
of each model in turn, and a step that does not follow the models does not
compile:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-relation-paths -->
```dart
final users = await User.query()
    .with_([
      // 'posts.comments.author'
      User.rels.posts.comments.author,
      // 'posts:id,title'
      User.rels.posts.only([Post.cols.id, Post.cols.title]),
    ])
    .whereHas(User.rels.posts.comments)
    .get();
```
<!-- /include -->

At run time a path is its string, so `with_`, `whereHas`, `has`, `load` and
the others behave exactly as with `'posts.comments.author'`, which stays
accepted. `nested(...)` builds the same path from tokens
(`User.rels.posts.nested(Post.rels.comments)`), for paths composed at run
time.

- **Imports.** The getters of `Post` live in `post.dart`, so a file using
  `User.rels.posts.comments` imports it. New projects have
  `lib/app/models/models.dart`, which exports every model and which
  `make:model` keeps up to date; one import brings every path. In older
  projects `model:sync` suggests adding it.
- **Names.** A relation named like a member of `RelationToken` (`name`,
  `nested`, `only`, or a member of `Object`) gets no getter, since the
  member would always win; `model:sync` warns, and `nested(...)` reaches it.
- **`MorphTo`.** Its model is only known at run time, so the path stops
  there; continue with `nested(...)` or a string.
- **Relations `model:sync` cannot read** (a closure with a body, a relation
  built by a helper) get no `rels` entry or getter, and `model:sync` says so.
- **What is checked.** Relation paths and column predicates
  (`User.cols.age.gte(18)`) are checked by the compiler. The two-argument
  `where(User.cols.firstName, 'Budi')` checks the column name but not the
  value's type: `where(User.cols.age, 'abc')` compiles.

### Relation aggregates

`withCount`, `withSum`, `withAvg`, `withMin`, `withMax` and `withExists` add
a column per relation, named as in Laravel (`posts_count`,
`orders_sum_total`, `orders_exists`); `'orders as paid_orders'` picks the
name, and a map adds a constraint:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#orm-aggregates -->
```dart
final users = await User.query()
    .withCount(User.rels.posts)
    .withSum(User.rels.orders, Order.cols.total)
    .withMax({
      User.rels.orders: (ModelQuery<Model> q) =>
          q.where(Order.cols.paid.eq(true)),
    }, Order.cols.total)
    .withExists(User.rels.orders)
    .get();
```
<!-- /include -->

`*_exists` reads as a `bool`. Sums and averages come back as the driver
returns them: numbers on SQLite, strings for `DECIMAL`/`numeric` results on
MySQL and PostgreSQL, as with Laravel's PDO. A `select()` after them keeps
these columns; in Laravel it takes them away.

### More on relations

```dart
BelongsTo<User>(() => User.definition, foreignKey: 'user_id').withDefault();
BelongsTo<User>(() => User.definition)
    .withDefault((post) => User()..setAttr('name', 'Guest'));

HasOne<Order>(() => Order.definition, foreignKey: 'user_id').latestOfMany();
HasOne<Attempt>(() => Attempt.definition).latestOfMany('score');
HasOne<Order>(() => Order.definition).oldestOfMany();
HasOne<Attempt>(() => Attempt.definition).ofMany('score', 'max');

await user.syncWithoutDetaching('roles', [1, 2]);
await user.toggle('roles', [1, 2]);
await user.updateExistingPivot('roles', 1, {'note': 'x'});

await user.sync('roles', {
  1: {'expires': true},
  2: null, // the id alone
});
```

`sync` and `toggle` take each id once and write their detaches and attaches in
one transaction, a savepoint when one is open: a failing insert leaves the pivot
as it was. As in Laravel, `attached` lists the ids in the order given and
`detached` in the order the pivot returned them (in Laravel with the keys they
had there, so its JSON can be an object when a row stays), and `'1'` is the id
`1`: the ids of a form can be given as they are, and a row that stays keeps its
other columns. Many rows go in batches the database takes, for `attach` and
`detach` too.

`attach`, `sync`, `syncWithoutDetaching` and `toggle` also take a map of the
ids, with pivot columns for each: Laravel's
`sync([1 => ['expires' => true], 2])`. They are written to the row of an id
that is attached. The two syncs write them to the row of an id that is
attached already too, and list it under `updated` when that changed it. The
keys of a map read from JSON are strings, which name the same ids.

In JSON a pivot with a `created_at` has it and its `updated_at` as dates
(`2026-01-02T03:04:05.000000Z`), as the timestamps of a model; its other
columns are as the driver gives them, as in Laravel.

`withDefault` stands in for a missing owner when the relation is loaded, and it
is not saved.

`latestOfMany`, `oldestOfMany` and `ofMany` pick one row of each parent, as
Laravel's do, and the relation holds that row alone:

- `relatedQuery` reads, counts, updates and deletes the picked row; `whereHas`,
  `withCount` and `withSum` see only that row; eager loading reads the picked
  row of every parent in one query.
- The row is picked first, and your conditions filter it after that:
  `user.relatedQuery<Order>('latestOrder').where('status', 'paid')` finds
  nothing when the latest order is not paid. It does not find the latest paid
  order.
- Rows with the same value go by the primary key. A row without a value
  (`NULL`) is never picked.
- Rows hidden by a global scope of the related model, soft deleted ones
  included, do not take part. `withTrashed()` and `withoutGlobalScopes()` on the
  query do not change the pick.

`updateQuietly` and `deleteQuietly` fire no events, as `saveQuietly`. A global
scope in `namedGlobalScopes` comes off with `withoutGlobalScope('active')`, and
`whereNone(['a', 'b'], 'like', '%x%')` matches rows where no column does.

## Polymorphic relations

A polymorphic relation lets one table belong to several models: comments on
posts and on videos, images of users and of products, tags shared by
everything. The child row stores the owner's type in `{name}_type` and its
key in `{name}_id`, exactly as Laravel stores them, so both frameworks can
read the same rows.

```dart
// Migration
schema.create('comments', (table) {
  table.id();
  table.morphs('commentable'); // commentable_type, commentable_id + index
  table.text('body');
});

// Post (and Video, the same way)
'comments': () =>
    MorphMany<Comment>(() => Comment.definition, morphName: 'commentable'),
'image': () => MorphOne<Image>(() => Image.definition, morphName: 'imageable'),
'tags': () => MorphToMany<Tag>(
  () => Tag.definition,
  morphName: 'taggable',
  relatedPivotKey: 'tag_id',
),

// Comment: the owner, a Post or a Video
'commentable': () =>
    MorphTo(types: [() => Post.definition, () => Video.definition]),

// Tag: the inverse of morphToMany
'posts': () => MorphedByMany<Post>(
  () => Post.definition,
  morphName: 'taggable',
  foreignPivotKey: 'tag_id',
),
```

- `MorphMany` / `MorphOne` work like `HasMany` / `HasOne`, filtered on the
  owner's type: eager loading, `relatedQuery`, `whereHas`, `withCount` and
  `create(parent, db, attributes)`, which fills both morph columns.
- `MorphTo` loads each row's owner, one query per stored type when eager
  loading, and nested relations (`with_(['commentable.author'])`) load per
  type. `associate(child, owner)` and `dissociate(child)` set the columns and
  the loaded relation, as those of a `BelongsTo` do;
  `touches: ['commentable']` updates the owner's timestamp.
- `MorphToMany` / `MorphedByMany` work like `BelongsToMany` (`attach`,
  `detach`, `sync`, `withPivot`) with the type column on the pivot table
  (`{name}s` by default, `taggables` here).
- `whereHasMorph('commentable', [Post.definition], (q, type) => ...)`,
  `whereDoesntHaveMorph` and their `orWhere*` forms query the owner. On a
  `MorphTo`, `whereHas` and `whereDoesntHave` check every type the relation
  knows.

The stored type is the model's `morphClass` (`App\Models\Post` by default,
like Laravel's class name). Register aliases as in Laravel; rows that still
hold the class name keep resolving:

```dart
Relation.morphMap({
  'post': () => Post.definition,
  'video': () => Video.definition,
});
// Or, so that every polymorphic model must have an alias:
Relation.enforceMorphMap({
  'post': () => Post.definition,
  'video': () => Video.definition,
});
```

Dart has no reflection, so a `MorphTo` cannot turn a stored class name into
a model on its own: every possible owner must be listed in `types:` or in
the morph map. For the same reason, `whereHas` on a `MorphTo` checks the
listed types, where Laravel reads the distinct types from the table.

## Scopes, soft deletes and events

- Local scopes (`scopes:`) are called with `query.scope('published')`;
  `globalScopes:` and `namedGlobalScopes:` apply to every query. As
  Laravel's `callScope` does, the conditions written before a scope and the
  scope's own conditions are each put in parentheses when they hold an
  `OR`, so a scope holds for every branch of the query:
  `where(a).orWhere(b)` on a model with a global scope `s` reads
  `(a OR b) AND s`, and a local scope `c OR d` after `where(a)` reads
  `a AND (c OR d)`. A local scope that starts with `orWhere` is joined with
  `OR`, as in Laravel. The other `or…` forms (`orWhereNull`, `orWhereIn`,
  ...) are grouped the same way: on a model with soft deletes,
  `where(a).orWhereNull(b)` reads `(a OR b IS NULL) AND deleted_at IS NULL`.
- The global scopes are applied to a copy of the query each time it runs,
  so a query can be extended and run again, and a scope with side effects
  runs once per run. Each scope runs on an empty condition list and its
  conditions are added as one group, so a scope cannot read or remove the
  conditions written before it (one that removes a condition finds an
  empty list: `wheres.removeLast()` throws), and a global scope that ends
  in a local scope (`q.where('team_id', id).scope('active')`) is grouped
  as a whole. A global scope that starts with `orWhere` is still joined
  with `AND`. These two are stricter than Laravel, where the inner scope's
  group and a leading `OR` reach the query's own conditions. When a local
  scope throws, the query gets back the where conditions, the global scope
  and trash settings, the eager loads and the `withCount` columns (and the
  other aggregates) it had before; anything else the scope did to it (an
  order, a join, a limit) stays.
- An `OR` written inside raw SQL (`whereRaw('a = ? OR b = ?')`) cannot be
  seen: write it in parentheses (`whereRaw('(a = ? OR b = ?)')`), or the
  scopes hold for its last branch only, as in Laravel.
- With `softDeletes: true`, `delete()` sets `deleted_at`, queries skip
  deleted rows (the `deleted_at IS NULL` condition is grouped like a global
  scope), and `withTrashed()`, `onlyTrashed()`, `withoutTrashed()`,
  `restore()` and `forceDelete()` have Laravel's effect. `withTrashed()`
  and `withoutGlobalScopes()` drop only the default `deleted_at IS NULL`;
  `onlyTrashed()` adds `deleted_at IS NOT NULL` and `withoutTrashed()`
  adds `deleted_at IS NULL`, and neither is dropped by a later call: so
  `onlyTrashed().withTrashed()` and `onlyTrashed().forceDelete()` reach
  soft deleted rows only, `withoutGlobalScopes().withoutTrashed()` live
  rows only, and `onlyTrashed().withoutTrashed()` no row. The differences
  from Laravel: the conditions of `onlyTrashed()` and `withoutTrashed()`
  hold for the whole query whatever the call order (Laravel adds them
  where they are called); `forceDelete()` on a query keeps the global
  scopes, which Laravel's builder `forceDelete` leaves out; `restore()`
  writes only soft deleted rows, where Laravel's (`withTrashed` and an
  update) writes every matching row; and the soft delete constraint has no
  scope name, so `withoutGlobalScope('SoftDeletingScope')` changes nothing,
  where Laravel's `withoutGlobalScope(SoftDeletingScope::class)` is
  `withTrashed()`: call `withTrashed()` instead.
- A model that exists finds its row by the key it was read or last saved
  with, as Laravel's `getKeyForSaveQuery()` and `getKeyForSelectQuery()`
  do: `save()`, `delete()` (a soft delete too), `forceDelete()`,
  `refresh()` and `fresh()` (a model that holds no such key goes by its
  current one). A key changed on the model and not saved is written to
  that row by `save()`, not used to find the row. When another query
  removed the row first, a save that changes the key throws a
  `ModelNotFoundException` and the model keeps the key it had (Laravel takes
  the new one, which can be another row's); a save that leaves the key alone
  writes nothing and returns `true`, as in Laravel.
  A soft delete writes
  `deleted_at` (and `updated_at` with timestamps) and marks only those
  saved, as Laravel does: the model's other unsaved changes stay dirty,
  and `restore()`, which saves through `save()`, writes them then.
  `model.keyForSaveQuery` is that key, for code that cleans up after a
  delete: the permission, media library and activity log packages name
  the row by it when they clean up after its delete or log it, Scout's
  `makeSearchable()` writes the embedding to that row,
  `daravel_test`'s model assertions (`assertModelExists`,
  `assertModelMissing`, `assertSoftDeleted`, `assertNotSoftDeleted`)
  check it, and `model:sync`
  writes no accessor of that name. Relations and queries about the model
  (`media()`, `activities()`, a `hasMany`) read by the key it holds, as in
  Laravel.
- A model that does not exist, never saved or deleted, is inserted by
  `save()`. `update()` of it returns `false`, with nothing assigned or
  written, and `refresh()` gives it back as it is, as in Laravel.
- A model read without its key (`select(['title'])`) can be read, not
  written: `save()` with a change, `delete()`, `forceDelete()`, `restore()`,
  `refresh()`, `fresh()` and `increment()` throw a `MissingAttributeException`
  that names the column, also when a key is set on the model afterwards.
  Laravel would write to the row of that key. Add the key to the `select`.
- Observers (`observers:`) receive `creating`, `created`, `updating`,
  `updated`, `saving`, `saved`, `deleting`, `deleted`, `restoring`,
  `restored`, `forceDeleting` and `forceDeleted`; returning `false` from a
  `*ing` hook cancels the operation. `forceDelete()` fires
  `forceDeleting`, then `deleting` and `deleted` as any delete does, then
  `forceDeleted`, as in Laravel: `model.isForceDeleting` is true in that
  `deleting` and `deleted`, for an observer that tells a soft delete from
  one for good. A model without soft deletes fires only `deleting` and
  `deleted` for it. On a model that exists, `model.increment()`
  and `decrement()` fire `updating` and `updated` (not `saving` and
  `saved`), as Laravel's do, and write the row by the key the model was
  read or last saved with, without global scopes; a model that does not exist is written by the
  key it holds, without events, and one without a key throws a
  `StateError` (save it first) where Laravel would raise every row of the
  table.
  `model.withoutEvents(() => model.increment('views'))` keeps them quiet;
  an `updating` or `updated` observer that increments the model it observes
  needs that form, or it runs again for its own write. As in Laravel, the
  database raises the column itself (`hits = hits + 1`), so a value an
  `updating` observer sets for it is not what is written (give it in
  `extra` to write it), a `NULL` column stays `NULL`, and the other values
  of `extra` (but `updated_at`) stay dirty after the write. On a model that
  exists, incrementing the primary key, or writing it through `extra` (by
  its name, in any case except on PostgreSQL, with the model's table or as
  a JSON path into it), throws; other SQL that reaches it, such as
  SQLite's `rowid`, is not seen. The model adds the amount to the value it
  holds as PHP does: a number, or text that is one, with only PHP's white
  space around it (`"5"` gives `6`, `" 1e3"` gives `1001.0`). A
  `Cast.decimalString` value is added to exactly, without a double, and
  rounded half up at the cast's places (`"1.50"` plus `0.005` gives
  `"1.51"`). Other text throws an `ArgumentError` before anything is
  written: hexadecimal, `NaN`, `1_000`, a no-break space around the digits,
  and text that only starts as a number (`"5abc"`, which PHP adds to with
  a warning).
- A global scope limits what is read, updated and deleted, not what is
  inserted or upserted through the builder (`Post.query().builder.upsert(...)`),
  as in Laravel: give the column yourself.
- A global scope limits which rows a bulk write of a model query touches
  (`update`, `increment`, `decrement`, `delete`, `forceDelete`, `restore`),
  not what it writes, and a bulk write fires no model events, as in
  Laravel: `Post.query().where('id', id).update({'tenant_id': other})`
  would move a row the tenant sees to another tenant. With timestamps
  `update`, `increment` and `decrement` write `updated_at` too, unless the
  values given (for the last two the third argument) name it.
  `bulkWriteGuards:` on the definition see each bulk write first
  (`write.kind`, the read-only
  `write.values` with the `updated_at` the model adds, `write.query`) and
  refuse it by throwing, in which case nothing is written:

  ```dart
  bulkWriteGuards: [
    (write) {
      if (write.writes('tenant_id')) {
        throw StateError('tenant_id cannot be changed in bulk');
      }
    },
  ],
  ```

  `write.kind` is `delete` for a soft delete (its values are the
  timestamps) and for a hard one (no values). `write.query` is the query
  as it was called: `forceDelete` also reaches soft deleted rows, unless it
  has `withoutTrashed()`, and `restore` only those. `write.writes(column)`
  reads a key as the database does: trimmed, with or without its table,
  without case (on PostgreSQL too, where a quoted `Tenant_ID` is another
  column, so the guard refuses rather than misses it), and a JSON path
  names the column it is in (`meta->a.tenant_id` writes `meta`). A guard
  runs in the caller's transaction, and one that throws there rolls it
  back with the rest. `withoutGlobalScopes()` does not turn the guards
  off, and a relation's query (`user.relatedQuery<Post>('posts')`) runs
  them too. Writes of a model instance (`save`, `update`,
  `model.increment`) are for observers, and `DB.table(...)` and the query
  builder under a model query (`query.builder.update(...)`) are not model
  queries: none of them runs the guards. Laravel has no equivalent.

## Differences from Laravel

The model's state follows Eloquent's, checked against Laravel 12 by a
conformance test. These differences are deliberate:

- **A cast applies when a value is set.** The attribute holds what the cast
  gives (`'5'` set on `Cast.integer` is held as `5`, `1.5` on
  `Cast.decimalString(2)` as `"1.50"`), and that is what `getDirty()`
  lists and `save()` writes; Laravel holds the value as given and casts it
  to read and compare.
- **A date given with an offset is stored as its instant in UTC**; Laravel
  stores its wall clock in that offset. `Cast.date` stores `Y-m-d`, where
  Laravel stores `Y-m-d H:i:s`.
- **Timestamps are held as `DateTime`.** `created_at`, `updated_at`,
  `deleted_at` and a `DateTime` set on a column without a date cast stay a
  `DateTime` until the row is read again; Laravel holds the text.
- **JSON keeps `1.0`.** Laravel writes a float without a fraction as an
  integer (`1.0` as `1`); Daravel writes `1.0`.
- **A string that is JSON text stays as it is** on `Cast.json` (see
  [Attributes](#attributes)); Laravel encodes every string.
- **A change is not taken for saved when it was not written.** Laravel
  loses these; Daravel writes them:
  - a value set by a `created`, `updated` or `saved` observer stays dirty,
    where Laravel's `finishSave()` syncs it as if it was saved (its column
    of an `increment()` too);
  - a save inside such an observer compares with what the row holds, so a
    value put back to the one before the save is written, and it finds the
    row of a save that changed the key;
  - a value set for a column and not saved when `increment()` raises it, or
    set by an `updating` observer of the increment, stays dirty: the
    database added to what the row held (`hits` 1 in the row and 50 on the
    model become 2 and 51), and the next `save()` writes the model's.
    Laravel marks the column saved;
  - after a save whose observer threw, the next one writes the same columns
    again, also a value put back to the one before. When that save changed
    the key, the next `save()`, `increment()`, `delete()`, `refresh()` or
    `fresh()` asks the database which key the row has, the new one or,
    after a rollback, the one from before; Laravel takes the one from
    before, and changes no row. With no row for either, `save()`,
    `increment()` and a soft delete throw a `ModelNotFoundException`, and
    with a row for each all of them throw a `StateError`;
  - `Cast.decimal` sees a change near zero (`0.0` to `1e-16`), and numbers
    without a cast compare by all their digits, where PHP's text keeps 14.
- **`increment()` and `decrement()`** name in `getChanges()` only the
  columns they wrote, set `updated_at` on the model and mark it saved;
  Laravel syncs every dirty attribute and writes `updated_at` to the row
  only. On a model that does not exist and has no key they throw a
  `StateError`, where Laravel would raise every row of the table. A
  `Cast.decimalString` sum is held as the cast writes it (`"2.50"`).
- **`replicate()` of a model with soft deletes** leaves `deleted_at` out,
  so the copy is not born trashed; Laravel copies it.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan model:show User` | `dartisan model:show User (models listed in bootstrap/models.dart)` | `ModelRegistry` | No class discovery: the registry is explicit, like migrations and jobs. |
| `$model->getMorphClass()` | `Relation.morphClassOf(User.definition)` | `Relation.morphClassOf` | The morph alias, else `ModelDefinition.morphClass` (`App\Models\User` by default). |
| `->firstOrFail()` | `.firstOrFail()` | `ModelQuery.firstOrFail` |  |
| `User::firstOrCreate / updateOrCreate` | `firstOrCreate / updateOrCreate` | `ModelQuery.updateOrCreate` | Through createOrFirst, as Laravel 12: a concurrent create returns the winner's row. After an orWhere the query's conditions are grouped first, (a OR b) AND attributes, also in updateOrInsert; Laravel reads a OR (b AND attributes). |
| `User::createOrFirst($attributes, $values)` | `await User.query().createOrFirst(attributes, values)` | `ModelQuery.createOrFirst` | In a savepoint inside a transaction. |
| `->with('user:id,name')` | `.with_('user:id,name')` | `ModelQuery.parseWith` | Keys the relation matches on are added when the selection leaves them out. |
| `->whereHas('posts.comments', fn) / whereDoesntHave / orWhereHas` | `.whereHas('posts.comments', (q) {...})` | `ModelQuery.orWhereDoesntHave` | Nested relations become nested EXISTS, as in Laravel. |
| `->whereHasMorph('commentable', [Post::class], fn)` | `.whereHasMorph('commentable', [Post.definition], (q, type) {...})` | `ModelQuery.whereHasMorph` |  |
| `->simplePaginate() / cursorPaginate()` | `.simplePaginate() / .cursorPaginate()` | `ModelQuery.cursorPaginate` |  |
| `->withTrashed() / onlyTrashed()` | `.withTrashed() / .onlyTrashed()` | `ModelQuery.withTrashed` |  |
| `withoutGlobalScope('active')` | `withoutGlobalScope('active')` | `ModelQuery.withoutGlobalScope` |  |
| `->withRelationshipAutoloading()` | `.withRelationshipAutoloading()` | `ModelQuery.withRelationshipAutoloading` |  |
| `$model->isDirty() / wasChanged()` | `model.isDirty() / wasChanged()` | `Model.isDirty` |  |
| `$model->getChanges()` | `model.getChanges()` | `Model.getChanges` |  |
| `$model->updateQuietly($attrs) / deleteQuietly()` | `model.updateQuietly(attrs) / deleteQuietly()` | `Model.updateQuietly` |  |
| `User::factory()->count(3)->create()` | `UserFactory().count(3).create()` | `ModelFactory` |  |
| `class DatabaseSeeder extends Seeder` | `final class DatabaseSeeder extends Seeder` | `Seeder` |  |
