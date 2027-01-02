<?php

// The Laravel side of bench/interop/by_chance.sh: reads one case as JSON from
// each line of stdin and writes what Laravel makes of it as one line to
// stdout, until stdin ends. What a case is, bench/bin/by_chance.dart says.

use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\Relations\Relation;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Pagination\Cursor;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Validator;
use Illuminate\Validation\ValidationException;

require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
// A warning is an exception, as in a request; stdout is for answers alone.
error_reporting(E_ALL);
ini_set('display_errors', 'stderr');

// The models of bench/lib/chance_tables.dart.
class ChanceUser extends Model
{
    use SoftDeletes;

    protected $table = 'users';

    protected $guarded = [];

    protected $casts = ['active' => 'boolean', 'score' => 'decimal:2', 'meta' => 'array', 'born' => 'date'];

    public function posts()
    {
        return $this->hasMany(ChancePost::class, 'user_id');
    }

    public function comments()
    {
        return $this->morphMany(ChanceComment::class, 'commentable');
    }
}

class ChancePost extends Model
{
    use SoftDeletes;

    protected $table = 'posts';

    protected $guarded = [];

    protected $casts = ['rating' => 'float', 'published_at' => 'datetime', 'meta' => 'array'];

    public function user()
    {
        return $this->belongsTo(ChanceUser::class, 'user_id');
    }

    public function tags()
    {
        return $this->belongsToMany(ChanceTag::class, 'post_tag', 'post_id', 'tag_id')->withPivot('level', 'note');
    }

    public function comments()
    {
        return $this->morphMany(ChanceComment::class, 'commentable');
    }
}

class ChanceComment extends Model
{
    protected $table = 'comments';

    protected $guarded = [];

    public function user()
    {
        return $this->belongsTo(ChanceUser::class, 'user_id');
    }
}

class ChanceTag extends Model
{
    public $timestamps = false;

    protected $table = 'tags';

    protected $guarded = [];

    public function posts()
    {
        return $this->belongsToMany(ChancePost::class, 'post_tag', 'tag_id', 'post_id')->withPivot('level')->withTimestamps();
    }
}

enum ChanceLevel: string
{
    case Low = 'low';
    case High = 'high';
}

class ChanceVault extends Model
{
    protected $table = 'vaults';

    protected $guarded = [];

    protected $casts = [
        'flag' => 'boolean', 'hits' => 'integer', 'price' => 'decimal:2', 'day' => 'date', 'at' => 'datetime:Y-m-d H:i',
        'options' => 'array', 'secret' => 'encrypted:array', 'level' => ChanceLevel::class,
    ];
}

Relation::morphMap(['user' => ChanceUser::class, 'post' => ChancePost::class]);

/** The 422 body of the handler, or the validated data. */
function validation(array $case): array
{
    $validator = Validator::make($case['data'], $case['rules']);
    if ($validator->passes()) {
        return ['validated' => $validator->validated()];
    }
    $exception = new ValidationException($validator);

    return ['message' => $exception->getMessage(), 'errors' => $exception->errors()];
}

/** What a step says: a closure, another query, raw SQL, or itself. */
function argument(mixed $of): mixed
{
    if (! is_array($of)) {
        return $of;
    }
    if (isset($of['table'])) {
        return steps(DB::table($of['table']), $of['steps']);
    }
    if (isset($of['steps'])) {
        return fn ($query) => steps($query, $of['steps']);
    }
    if (isset($of['raw'])) {
        return DB::raw($of['raw']);
    }

    return array_map(argument(...), $of);
}

/** Each step is a method of the query and its arguments. */
function steps(mixed $query, array $steps): mixed
{
    foreach ($steps as $step) {
        $query->{$step[0]}(...array_map(argument(...), array_slice($step, 1)));
    }

    return $query;
}

const MODELS = ['users' => ChanceUser::class, 'posts' => ChancePost::class, 'comments' => ChanceComment::class, 'tags' => ChanceTag::class, 'vaults' => ChanceVault::class];

function query(array $case): mixed
{
    $query = $case['as'] === 'table' ? DB::table($case['from']) : MODELS[$case['from']]::query();
    steps($query, $case['steps']);
    $end = $case['end'];
    switch ($end[0]) {
        case 'paginate':
        case 'simplePaginate':
            return $query->{$end[0]}($end[1], ['*'], 'page', $end[2])->withPath('/list')->toArray();
        case 'cursorPaginate': // To the last page, and one back.
            $pages = [];
            $cursor = null;
            for ($i = 0; $i < 12; $i++) {
                $page = (clone $query)->cursorPaginate($end[1], ['*'], 'cursor', $cursor)->withPath('/list');
                $pages[] = $page->toArray();
                $cursor = Cursor::fromEncoded($page->nextCursor()?->encode());
                if ($cursor === null) {
                    if ($back = Cursor::fromEncoded($page->previousCursor()?->encode())) {
                        $pages[] = (clone $query)->cursorPaginate($end[1], ['*'], 'cursor', $back)->withPath('/list')->toArray();
                    }
                    break;
                }
            }

            return $pages;
        case 'chunk':
            $pages = [];
            $query->chunk($end[1], function ($models) use (&$pages) {
                $pages[] = $models->map(fn ($model) => $model->toArray()['id'])->all();
            });

            return $pages;
        default:
            return $query->{$end[0]}(...array_slice($end, 1));
    }
}

/** The steps in a transaction, what each gives, and the rows after them. */
function write(array $case): array
{
    Carbon::setTestNow('2026-05-05 10:20:30');
    DB::beginTransaction();
    try {
        // As the client reads it, before the next step changes the model.
        $gave = array_map(fn ($step) => json_decode(json_encode(done($step), JSON_PRESERVE_ZERO_FRACTION), true), $case['steps']);
        $rows = [];
        $type = in_array(DB::getDriverName(), ['mysql', 'mariadb']) ? 'char' : 'text';
        foreach ($case['look'] as $table => $columns) {
            $texts = implode(', ', array_map(fn ($column) => "cast($column as $type) as $column", explode(', ', $columns)));
            $rows[$table] = DB::select("select $texts from $table order by ".($table === 'post_tag' ? '1, 2, 3, 4, 5, 6' : 'id'));
        }

        return ['gave' => $gave, 'rows' => $rows];
    } finally {
        DB::rollBack();
    }
}

function done(array $step): mixed
{
    $on = $step['on'];
    $values = $step['values'] ?? [];
    $doing = $step['do'];
    if ($on === 'post_tag') {
        $parent = MODELS[$step['from']]::find($step['id']);
        $relation = $parent?->{$step['from'] === 'posts' ? 'tags' : 'posts'}();

        return match (true) {
            $parent === null => null,
            $doing === 'updateExistingPivot' => $relation->updateExistingPivot($step['ids'], $step['pivot']),
            default => $relation->{$doing}($step['ids']),
        };
    }
    $query = MODELS[$on]::query();
    switch ($doing) {
        case 'create':
            return $query->create($values);
        case 'firstOrCreate':
        case 'updateOrCreate':
            return $query->{$doing}($step['match'], $values);
        case 'upsert':
            DB::table($on)->upsert($step['rows'], $step['by'], $step['update']);

            return null;
        case 'bulkUpdate':
            return steps($query, $step['where'])->update($values);
        case 'bulkIncrement':
            return steps($query, $step['where'])->increment($step['column'], $step['by']);
        case 'bulkDelete':
            return steps($query, $step['where'])->delete();
    }
    $model = ($doing === 'restore' ? $query->withTrashed() : $query)->find($step['id']);
    if ($model === null) {
        return null;
    }
    $gave = match ($doing) {
        'update' => $model->update($values),
        'increment', 'decrement' => $model->{$doing}($step['column'], $step['by'], $values),
        default => $model->{$doing}(),
    };
    $changed = array_keys($model->getChanges());
    sort($changed);

    return ['gave' => $gave, 'model' => $model, 'changed' => $changed];
}

$answer = [
    'version' => fn () => ['laravel' => app()->version(), 'php' => PHP_VERSION, 'database' => DB::getDriverName()],
    'run' => function (array $case) {
        foreach ($case['sql'] as $sql) {
            DB::unprepared($sql);
        }

        return ['ran' => count($case['sql'])];
    },
    'validation' => validation(...),
    'query' => query(...),
    'write' => write(...),
];

while (($line = fgets(STDIN)) !== false) {
    $case = json_decode($line, true, 512, JSON_THROW_ON_ERROR);
    try {
        $said = $answer[$case['kind']]($case);
    } catch (Throwable $error) {
        $said = ['throws' => $error::class, 'why' => mb_substr($error->getMessage(), 0, 300)];
    }
    fwrite(STDOUT, json_encode($said, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PRESERVE_ZERO_FRACTION)."\n");
}
