<?php

// Writes the golden for a model's dirty and original state: what Eloquent
// reports through getDirty(), isDirty(), getChanges(), wasChanged(),
// getRawOriginal() and getAttributes() after each step of the scenarios
// below, and what the table holds then.
//
//   php laravel_model_dirty.php <path to vendor/autoload.php> > laravel_model_dirty.json
//
// The golden is from Laravel 13.48.0 on PHP 8.3.6; Laravel 12.77.0 writes
// the same scenarios. That PHP has no mbstring extension, which Laravel
// requires: the mb_split shim below stands in for it, and every name it
// splits is ASCII.
//
// No database driver is needed: the connection hands out a query builder
// that keeps the rows in memory and runs only the queries these scenarios
// make (find by key, insert, update, increment, delete). It stores a
// value as the SQLite driver binds it (a date as `Y-m-d H:i:s`, a boolean
// as 0 or 1) and gives it back as it was stored, as a SQLite column without
// a declared type does. The Dart test creates its tables that way. PDO
// binds a float as text, which this store does not copy, so a float
// written to a row is an error.
//
// A scenario is [id, model, steps]. The models:
// - `probe`: table `probes`, no timestamps, `$guarded = ['secret']`, casts
//   count integer, price float, amount decimal:2, flag boolean, meta array,
//   doc json, seen_at datetime, day date;
// - `stamp`: table `stamps`, timestamps, nothing guarded;
// - `soft`: table `soft_probes`, timestamps and soft deletes.
// A step is a list, the first item its name:
// - ["row", {column: value}]: inserts a row into the model's table;
// - ["store", id, {column: value}]: changes a row behind the model;
// - ["find", id], ["new"]: the model is the row of that key, or new;
// - ["set", key, value]: `$model->key = value`;
// - ["setDate", key, iso8601]: sets a date object of that instant, in UTC;
// - ["fill", {...}], ["forceFill", {...}], ["update", {...}];
// - ["save"], ["refresh"], ["touch"], ["delete"], ["syncOriginal"];
// - ["increment", column, amount, extra], ["decrement", ...];
// - ["replicate"]: the model is its replicate();
// - ["setRelation", name]: an empty collection under that name;
// - ["readAndChange", key]: reads the cast value of key (an array) and
//   changes the copy read, without setting it back;
// - ["hold"]: keeps getAttributes() and getRawOriginal() as they are now;
// - ["get", key]: reads the value of key, recorded as {"read": value};
// - ["clock", "Y-m-d H:i:s"]: the time now, in UTC;
// - ["obs"]: records the state (see observe()).
// A step that throws records {"error": "class: message"} and ends its
// scenario.

use Carbon\Carbon;
use Illuminate\Database\Connection;
use Illuminate\Database\ConnectionResolver;
use Illuminate\Database\Eloquent\Collection;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Database\Query\Builder as QueryBuilder;
use Illuminate\Database\Query\Grammars\SQLiteGrammar;
use Illuminate\Database\Query\Processors\Processor;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_model_dirty.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

date_default_timezone_set('UTC');

// Without the mbstring extension, Composer's polyfill has no mb_split,
// which Str::studly() calls for every attribute name; the names here are
// ASCII.
if (! function_exists('mb_split')) {
    function mb_split(string $pattern, string $string, int $limit = -1): array|false
    {
        return preg_split('/'.$pattern.'/u', $string, $limit);
    }
}

// The tables: their columns, in order, and their rows.
final class Store
{
    public const COLUMNS = [
        'probes' => ['id', 'name', 'hits', 'note', 'secret', 'count', 'price', 'amount', 'flag', 'meta', 'doc', 'seen_at', 'day', 'deleted_at'],
        'stamps' => ['id', 'name', 'hits', 'created_at', 'updated_at'],
        'soft_probes' => ['id', 'name', 'hits', 'created_at', 'updated_at', 'deleted_at'],
    ];

    public static array $rows = [];

    public static array $next = [];

    public static function reset(): void
    {
        self::$rows = array_map(fn () => [], self::COLUMNS);
        self::$next = array_map(fn () => 1, self::COLUMNS);
    }

    public static function insert(string $table, array $values): int
    {
        $row = [];
        foreach (self::COLUMNS[$table] as $column) {
            $row[$column] = $values[$column] ?? null;
        }
        foreach (array_keys($values) as $column) {
            if (! array_key_exists($column, $row)) {
                throw new RuntimeException("no column $table.$column");
            }
        }
        $row['id'] ??= self::$next[$table];
        self::$next[$table] = max(self::$next[$table], $row['id'] + 1);
        self::$rows[$table][] = $row;

        return $row['id'];
    }

    public static function sorted(string $table): array
    {
        $rows = self::$rows[$table];
        usort($rows, fn ($a, $b) => $a['id'] <=> $b['id']);

        return $rows;
    }
}

// The rows of the table that the wheres select, by position.
class MemoryBuilder extends QueryBuilder
{
    private function column(string $name): string
    {
        $parts = explode('.', $name);

        return end($parts);
    }

    private function same(mixed $a, mixed $b): bool
    {
        // As SQLite compares a value without affinity: numbers by value,
        // anything else only with its own kind.
        if ((is_int($a) || is_float($a)) && (is_int($b) || is_float($b))) {
            return $a == $b;
        }

        return $a === $b;
    }

    private function selected(): array
    {
        $positions = [];
        foreach (Store::$rows[$this->from] as $position => $row) {
            foreach ($this->wheres as $where) {
                $value = $row[$this->column($where['column'])];
                $ok = match ($where['type']) {
                    'Basic' => $where['operator'] === '=' && $value !== null && $this->same($value, $where['value']),
                    'Null' => $value === null,
                    'NotNull' => $value !== null,
                    'In' => (bool) array_filter($where['values'], fn ($v) => $value !== null && $this->same($value, $v)),
                    default => throw new RuntimeException('where '.$where['type']),
                };
                if (! $ok) {
                    continue 2;
                }
            }
            $positions[] = $position;
        }

        return $positions;
    }

    private function prepared(array $values): array
    {
        $out = [];
        foreach ($this->connection->prepareBindings($values) as $key => $value) {
            if ($value instanceof Illuminate\Contracts\Database\Query\Expression) {
                throw new RuntimeException('expression for '.$key);
            }
            if (is_float($value)) {
                throw new RuntimeException('float for '.$key);
            }
            $out[$this->column($key)] = $value;
        }

        return $out;
    }

    protected function runSelect()
    {
        $rows = [];
        foreach ($this->selected() as $position) {
            $rows[] = (object) Store::$rows[$this->from][$position];
        }

        return $this->limit === null ? $rows : array_slice($rows, 0, $this->limit);
    }

    public function insertGetId(array $values, $sequence = null)
    {
        return Store::insert($this->from, $this->prepared($values));
    }

    public function insert(array $values)
    {
        foreach (array_is_list($values) ? $values : [$values] as $row) {
            Store::insert($this->from, $this->prepared($row));
        }

        return true;
    }

    public function update(array $values)
    {
        $values = $this->prepared($values);
        $positions = $this->selected();
        foreach ($positions as $position) {
            Store::$rows[$this->from][$position] = array_merge(Store::$rows[$this->from][$position], $values);
        }

        return count($positions);
    }

    public function incrementEach(array $columns, array $extra = [])
    {
        $extra = $this->prepared($extra);
        $positions = $this->selected();
        foreach ($positions as $position) {
            $row = &Store::$rows[$this->from][$position];
            foreach ($columns as $column => $amount) {
                $column = $this->column($column);
                // NULL + 1 is NULL.
                $row[$column] = $row[$column] === null ? null : $row[$column] + $amount;
            }
            $row = array_merge($row, $extra);
            unset($row);
        }

        return count($positions);
    }

    public function decrementEach(array $columns, array $extra = [])
    {
        return $this->incrementEach(array_map(fn ($amount) => -$amount, $columns), $extra);
    }

    public function delete($id = null)
    {
        $positions = $this->selected();
        foreach ($positions as $position) {
            unset(Store::$rows[$this->from][$position]);
        }

        return count($positions);
    }
}

// A connection whose queries are MemoryBuilders; any SQL is an error.
class MemoryConnection extends Connection
{
    public function query()
    {
        return new MemoryBuilder($this, $this->getQueryGrammar(), $this->getPostProcessor());
    }

    // fill() asks for the columns when `$guarded` names some.
    public function getSchemaBuilder()
    {
        return new class($this) extends Illuminate\Database\Schema\Builder
        {
            public function getColumnListing($table)
            {
                return Store::COLUMNS[$table];
            }
        };
    }

    public function select($query, $bindings = [], $useReadPdo = true, array $fetchUsing = [])
    {
        throw new RuntimeException('select: '.$query);
    }

    public function statement($query, $bindings = [])
    {
        throw new RuntimeException('statement: '.$query);
    }

    public function affectingStatement($query, $bindings = [])
    {
        throw new RuntimeException('affectingStatement: '.$query);
    }
}

class Probe extends Model
{
    public $timestamps = false;

    protected $guarded = ['secret'];

    protected $casts = [
        'count' => 'integer',
        'price' => 'float',
        'amount' => 'decimal:2',
        'flag' => 'boolean',
        'meta' => 'array',
        'doc' => 'json',
        'seen_at' => 'datetime',
        'day' => 'date',
    ];
}

class Stamp extends Model
{
    protected $guarded = [];
}

class SoftProbe extends Model
{
    use SoftDeletes;

    protected $guarded = [];
}

const MODELS = ['probe' => Probe::class, 'stamp' => Stamp::class, 'soft' => SoftProbe::class];

$connection = new MemoryConnection(fn () => throw new RuntimeException('no database'), 'app', '', ['name' => 'app']);
$connection->setQueryGrammar(new SQLiteGrammar($connection));
$connection->setPostProcessor(new Processor());
$resolver = new ConnectionResolver(['app' => $connection]);
$resolver->setDefaultConnection('app');
Model::setConnectionResolver($resolver);

$scenarios = [
    // A model read from its row, and plain values set on it.
    '["read-clean","probe",[["row",{"name":"Ann","hits":5}],["find",1],["obs"]]]',
    '["string-same-value","probe",[["row",{"name":"Ann"}],["find",1],["set","name","Ann"],["obs"],["set","name","Bob"],["obs"],["set","name","Ann"],["obs"]]]',
    '["uncast-numeric-string","probe",[["row",{"hits":5}],["find",1],["set","hits","5"],["obs"],["set","hits","5.0"],["obs"],["set","hits",5.0],["obs"],["set","hits"," 5"],["obs"],["set","hits","05"],["obs"]]]',
    '["uncast-float-original","probe",[["row",{"hits":1.5}],["find",1],["set","hits","1.5"],["obs"],["set","hits","1.50"],["obs"]]]',
    '["uncast-null","probe",[["row",{"name":"Ann","note":null}],["find",1],["set","note",null],["obs"],["set","note",""],["obs"],["set","name",null],["obs"]]]',
    '["uncast-zero-null-false","probe",[["row",{"hits":0}],["find",1],["set","hits",null],["obs"],["set","hits",false],["obs"],["set","hits",0],["obs"]]]',
    '["attribute-not-in-original","probe",[["row",{"name":"Ann"}],["find",1],["set","extra","x"],["obs"],["set","extra",null],["obs"]]]',
    // Casts: the value set is compared with the original through the cast.
    '["int-cast","probe",[["row",{"count":5}],["find",1],["set","count","5"],["obs"],["set","count",5.9],["obs"],["set","count","5abc"],["obs"],["set","count",true],["obs"],["set","count",6],["obs"]]]',
    '["int-cast-string-original","probe",[["row",{"count":"5"}],["find",1],["obs"],["set","count",5],["obs"],["set","count","5"],["obs"]]]',
    '["float-cast","probe",[["row",{"price":1.5}],["find",1],["set","price","1.5"],["obs"],["set","price",1.5000000000000002],["obs"],["set","price",1.6],["obs"]]]',
    '["float-cast-null-original","probe",[["row",{"price":null}],["find",1],["set","price",0],["obs"],["set","price",null],["obs"]]]',
    '["float-cast-string-original","probe",[["row",{"price":"1.50"}],["find",1],["obs"],["set","price",1.5],["obs"]]]',
    '["decimal-cast","probe",[["row",{"amount":"1.50"}],["find",1],["set","amount","1.5"],["obs"],["set","amount",1.499],["obs"],["set","amount",1.5],["obs"],["set","amount","1.51"],["obs"]]]',
    '["decimal-cast-float-original","probe",[["row",{"amount":1.5}],["find",1],["obs"],["set","amount","1.50"],["obs"]]]',
    '["boolean-cast","probe",[["row",{"flag":1}],["find",1],["set","flag",true],["obs"],["set","flag","1"],["obs"],["set","flag",1],["obs"],["set","flag",false],["obs"],["set","flag",0],["obs"]]]',
    '["boolean-cast-zero","probe",[["row",{"flag":0}],["find",1],["set","flag",false],["obs"],["set","flag",""],["obs"],["set","flag","0"],["obs"]]]',
    '["array-cast-order","probe",[["row",{"meta":"{\"a\":1,\"b\":2}"}],["find",1],["set","meta",{"a":1,"b":2}],["obs"],["set","meta",{"b":2,"a":1}],["obs"]]]',
    '["array-cast-spacing","probe",[["row",{"meta":"{\"a\": 1, \"b\": 2}"}],["find",1],["obs"],["set","meta",{"a":1,"b":2}],["obs"]]]',
    '["array-cast-number-kind","probe",[["row",{"meta":"{\"a\":1.0}"}],["find",1],["set","meta",{"a":1}],["obs"],["set","meta",{"a":1.0}],["obs"]]]',
    '["array-cast-read-and-change","probe",[["row",{"meta":"{\"a\":1}"}],["find",1],["readAndChange","meta"],["obs"]]]',
    '["json-cast-list","probe",[["row",{"doc":"[1,2]"}],["find",1],["set","doc",[1,2]],["obs"],["set","doc","[1,2]"],["obs"],["set","doc",[2,1]],["obs"]]]',
    '["json-cast-null","probe",[["row",{"doc":null}],["find",1],["set","doc",null],["obs"],["set","doc",[]],["obs"]]]',
    '["datetime-cast","probe",[["row",{"seen_at":"2026-01-02 03:04:05"}],["find",1],["setDate","seen_at","2026-01-02T03:04:05Z"],["obs"],["set","seen_at","2026-01-02T03:04:05Z"],["obs"],["set","seen_at","2026-01-02 03:04:05"],["obs"],["set","seen_at","2026-01-02T10:04:05+07:00"],["obs"],["setDate","seen_at","2026-01-02T03:04:06Z"],["obs"]]]',
    '["datetime-cast-fraction-original","probe",[["row",{"seen_at":"2026-01-02 03:04:05.000000"}],["find",1],["obs"],["setDate","seen_at","2026-01-02T03:04:05Z"],["obs"]]]',
    '["datetime-cast-iso-original","probe",[["row",{"seen_at":"2026-01-02T03:04:05Z"}],["find",1],["setDate","seen_at","2026-01-02T03:04:05Z"],["obs"]]]',
    '["date-cast","probe",[["row",{"day":"2026-01-02"}],["find",1],["set","day","2026-01-02"],["obs"],["set","day","2026-01-02 00:00:00"],["obs"],["setDate","day","2026-01-02T00:00:00Z"],["obs"],["set","day","2026-01-03"],["obs"]]]',
    // Mass assignment.
    '["fill-guarded","probe",[["row",{"name":"Ann","secret":"s"}],["find",1],["fill",{"name":"Bob","secret":"x"}],["obs"],["forceFill",{"secret":"x"}],["obs"]]]',
    '["fill-same-values","probe",[["row",{"name":"Ann","hits":5}],["find",1],["fill",{"name":"Ann","hits":5}],["obs"]]]',
    '["update-method","probe",[["row",{"name":"Ann","secret":"s"}],["find",1],["update",{"name":"Bob","secret":"x"}],["obs"]]]',
    // Saving, and what the last save changed.
    '["save-changes","probe",[["row",{"name":"Ann","hits":5}],["find",1],["set","name","Bob"],["save"],["obs"],["save"],["obs"],["set","hits",6],["save"],["obs"],["set","hits",6],["save"],["obs"]]]',
    '["save-insert","probe",[["new"],["set","name","Ann"],["set","hits",5],["save"],["obs"],["set","name","Bob"],["save"],["obs"]]]',
    '["refresh","probe",[["row",{"name":"Ann","hits":5}],["find",1],["set","name","Bob"],["save"],["store",1,{"hits":9}],["set","note","x"],["refresh"],["obs"]]]',
    '["sync-original","probe",[["row",{"name":"Ann"}],["find",1],["set","name","Bob"],["syncOriginal"],["obs"]]]',
    '["held-maps-do-not-change","probe",[["row",{"name":"Ann"}],["find",1],["hold"],["set","name","Bob"],["obs"],["save"],["obs"]]]',
    '["relation-not-dirty","probe",[["row",{"name":"Ann"}],["find",1],["setRelation","posts"],["obs"]]]',
    // increment() and decrement().
    '["increment","probe",[["row",{"name":"Ann","hits":5}],["find",1],["set","name","Bob"],["increment","hits",2,{"note":"x"}],["obs"]]]',
    '["decrement","probe",[["row",{"hits":5}],["find",1],["decrement","hits",3,{}],["obs"],["decrement","hits",1,{}],["obs"]]]',
    '["increment-cast","probe",[["row",{"count":5,"price":1.5}],["find",1],["increment","count",1,{}],["obs"],["increment","price",0.25,{}],["obs"]]]',
    '["increment-null","probe",[["row",{"hits":null}],["find",1],["increment","hits",1,{}],["obs"]]]',
    '["increment-string-value","probe",[["row",{"hits":"5"}],["find",1],["increment","hits",1,{}],["obs"]]]',
    '["increment-timestamps","stamp",[["row",{"name":"Ann","hits":5,"created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["clock","2026-01-02 03:04:05"],["increment","hits",1,{}],["obs"]]]',
    '["increment-not-saved","probe",[["row",{"hits":1}],["row",{"hits":2}],["new"],["set","hits",10],["increment","hits",1,{}],["obs"]]]',
    // Timestamps.
    '["touch","stamp",[["row",{"name":"Ann","created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["clock","2026-01-02 03:04:05"],["touch"],["obs"]]]',
    '["timestamps-update","stamp",[["row",{"name":"Ann","created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["clock","2026-01-02 03:04:05"],["set","name","Bob"],["save"],["obs"],["set","updated_at","2024-01-01 00:00:00"],["save"],["obs"]]]',
    '["timestamps-insert","stamp",[["clock","2026-01-02 03:04:05"],["new"],["set","name","Ann"],["save"],["obs"]]]',
    '["timestamps-insert-null-created-at","stamp",[["clock","2026-01-02 03:04:05"],["new"],["set","name","Ann"],["set","created_at",null],["save"],["obs"]]]',
    // replicate().
    '["replicate","probe",[["row",{"name":"Ann","hits":5,"meta":"{\"a\":1}","deleted_at":"2025-01-01 00:00:00"}],["find",1],["setRelation","posts"],["replicate"],["obs"],["save"],["obs"]]]',
    '["replicate-timestamps","stamp",[["row",{"name":"Ann","created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["replicate"],["obs"]]]',
    // The key the row is found by (#838) and a soft delete.
    '["key-change-save","probe",[["row",{"name":"Ann"}],["row",{"name":"Cy"}],["find",1],["set","id",5],["obs"],["save"],["obs"]]]',
    '["key-change-refresh","probe",[["row",{"name":"Ann"}],["row",{"name":"Cy"}],["find",1],["set","id",2],["refresh"],["obs"]]]',
    '["key-change-increment","probe",[["row",{"name":"Ann","hits":5}],["row",{"name":"Cy","hits":7}],["find",1],["set","id",2],["increment","hits",1,{}],["obs"]]]',
    '["soft-delete","soft",[["row",{"name":"Ann","created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["clock","2026-01-02 03:04:05"],["set","name","Bob"],["delete"],["obs"]]]',
    // Cast values written to the row and read back, and the same instant
    // set on a timestamp in the other form.
    '["cast-save","probe",[["row",{"name":"Ann"}],["find",1],["set","count","7"],["set","amount","1.5"],["set","flag",true],["set","meta",{"a":1}],["setDate","seen_at","2026-01-02T03:04:05Z"],["setDate","day","2026-01-02T00:00:00Z"],["save"],["obs"],["find",1],["obs"]]]',
    '["increment-decimal","probe",[["row",{"amount":"1.50"}],["find",1],["increment","amount",1,{}],["obs"]]]',
    '["json-cast-plain-string","probe",[["row",{"doc":null}],["find",1],["set","doc","hello"],["obs"],["save"],["obs"],["get","doc"],["find",1],["get","doc"]]]',
    '["timestamps-same-instant","stamp",[["row",{"name":"Ann","created_at":"2025-01-01 00:00:00","updated_at":"2025-01-01 00:00:00"}],["find",1],["clock","2026-01-02 03:04:05"],["set","name","Bob"],["save"],["set","updated_at","2026-01-02 03:04:05"],["obs"],["refresh"],["setDate","updated_at","2026-01-02T03:04:05Z"],["obs"],["clock","2026-01-03 00:00:00"],["set","name","Cy"],["save"],["obs"]]]',
];

// A value as JSON: a date object as `<date Y-m-d H:i:s>` in UTC (with
// microseconds when it has them), so that it differs from the text a
// column holds, a map with its keys in order.
function plain(mixed $value): mixed
{
    if ($value instanceof DateTimeInterface) {
        $utc = Carbon::instance($value)->utc();

        return '<date '.$utc->format((int) $utc->format('u') === 0 ? 'Y-m-d H:i:s' : 'Y-m-d H:i:s.u').'>';
    }
    if (is_array($value)) {
        return array_is_list($value) && $value !== [] ? array_map('plain', $value) : (object) array_map('plain', $value);
    }

    return $value;
}

function observe(Model $model, string $table, ?array $held): array
{
    $keys = array_unique(array_merge(array_keys($model->getAttributes()), array_keys($model->getRawOriginal())));
    $dirtyKeys = array_values(array_filter($keys, fn ($key) => $model->isDirty($key)));
    sort($dirtyKeys);
    $relations = array_keys($model->getRelations());
    sort($relations);

    return [
        'attributes' => plain($model->getAttributes()),
        'original' => plain($model->getRawOriginal()),
        'dirty' => plain($model->getDirty()),
        'isDirty' => $model->isDirty(),
        'dirtyKeys' => $dirtyKeys,
        'changes' => plain($model->getChanges()),
        'wasChanged' => $model->wasChanged(),
        'exists' => $model->exists,
        'relations' => $relations,
        'rows' => array_map(fn ($row) => plain($row), Store::sorted($table)),
        'held' => $held === null ? null : ['attributes' => plain($held[0]), 'original' => plain($held[1])],
    ];
}

$rows = [];
foreach ($scenarios as $written) {
    [$id, $kind, $steps] = json_decode($written, true, 512, JSON_THROW_ON_ERROR);
    Store::reset();
    Carbon::setTestNow(Carbon::parse('2026-01-01 00:00:00', 'UTC'));
    $class = MODELS[$kind];
    $table = (new $class)->getTable();
    $model = null;
    $held = null;
    $observations = [];
    foreach ($steps as $step) {
        try {
            switch ($step[0]) {
                case 'row': Store::insert($table, $step[1]);
                    break;
                case 'store':
                    foreach (Store::$rows[$table] as $position => $row) {
                        if ($row['id'] === $step[1]) {
                            Store::$rows[$table][$position] = array_merge($row, $step[2]);
                        }
                    }
                    break;
                case 'find': $model = $class::find($step[1]);
                    break;
                case 'new': $model = new $class;
                    break;
                case 'set': $model->{$step[1]} = $step[2];
                    break;
                case 'setDate': $model->{$step[1]} = Carbon::parse($step[2])->utc();
                    break;
                case 'fill': $model->fill($step[1]);
                    break;
                case 'forceFill': $model->forceFill($step[1]);
                    break;
                case 'update': $model->update($step[1]);
                    break;
                case 'save': $model->save();
                    break;
                case 'refresh': $model->refresh();
                    break;
                case 'touch': $model->touch();
                    break;
                case 'delete': $model->delete();
                    break;
                case 'syncOriginal': $model->syncOriginal();
                    break;
                case 'increment': $model->increment($step[1], $step[2], $step[3]);
                    break;
                case 'decrement': $model->decrement($step[1], $step[2], $step[3]);
                    break;
                case 'replicate': $model = $model->replicate();
                    break;
                case 'setRelation': $model->setRelation($step[1], new Collection());
                    break;
                case 'readAndChange':
                    $value = $model->{$step[1]};
                    $value['changed'] = true;
                    break;
                case 'hold': $held = [$model->getAttributes(), $model->getRawOriginal()];
                    break;
                case 'get': $observations[] = ['read' => plain($model->{$step[1]})];
                    break;
                case 'clock': Carbon::setTestNow(Carbon::parse($step[1], 'UTC'));
                    break;
                case 'obs': $observations[] = observe($model, $table, $held);
                    break;
                default: throw new RuntimeException('unknown step '.$step[0]);
            }
        } catch (Throwable $e) {
            $observations[] = ['error' => get_class($e).': '.$e->getMessage()];
            break;
        }
    }
    // The steps as written: an empty object stays one.
    $rows[] = [$id, $kind, json_decode($written, false, 512, JSON_THROW_ON_ERROR)[2], $observations];
}

$flags = JSON_PRESERVE_ZERO_FRACTION | JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR;
echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo "  \"scenarios\": [\n";
foreach ($rows as $i => $row) {
    echo '    '.json_encode($row, $flags).($i + 1 < count($rows) ? ',' : '')."\n";
}
echo "  ]\n}\n";
