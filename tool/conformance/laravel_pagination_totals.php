<?php

// Writes the golden for the total of `paginate` and for the aggregates of
// a query whose rows are not those of its table: grouped, with `having`,
// distinct, a union, locked.
//
//   php laravel_pagination_totals.php <path to vendor/autoload.php> > laravel_pagination_totals.json
//
// Every case runs three times: on SQLite in memory, with the rows of
// `$items` and `$parts` below, for its outcome, and with the MySQL and the
// PostgreSQL grammar on a connection that records the statements and
// answers a count with 9 and a page with no rows.
//
// A row is [id, calls, end, sql, outcome]:
// - calls: the calls on `DB::table('items')`, [method, argument...] each;
//   the query of a `union` or `unionAll` is a list of such calls;
// - end: the call that runs the query. `paginate` is given the page size
//   and the page, and an aggregate the column, or {"raw": sql} for raw SQL;
// - sql: per grammar, the statements that ran, [sql, bindings] each;
// - outcome: {"total": n, "data": rows} of a page, {"value": v} of an
//   aggregate, or {"error": class} of what SQLite or Laravel refused.
//
// A case below is the row without `sql` and `outcome`, as JSON, printed as
// it is written here. No case holds a single quote or a backslash.

use Illuminate\Database\Connection;
use Illuminate\Database\Query\Expression;
use Illuminate\Database\Query\Grammars\MySqlGrammar;
use Illuminate\Database\Query\Grammars\PostgresGrammar;
use Illuminate\Database\Query\Processors\Processor;
use Illuminate\Database\SQLiteConnection;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_pagination_totals.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

class RecordingConnection extends Connection
{
    public array $statements = [];

    public function select($query, $bindings = [], $useReadPdo = true, array $fetchUsing = [])
    {
        $this->statements[] = [$query, array_values($bindings)];

        return str_contains($query, 'aggregate') ? [(object) ['aggregate' => 9]] : [];
    }
}

$items = [[1, 'a', 1], [2, 'a', 2], [3, 'a', 3], [4, 'b', 10], [5, 'b', 20], [6, 'c', 5]];
$parts = [[1, 1], [2, 1], [3, 2], [4, 4]];

$cases = [
    // A page of groups.
    '["grouped",[["select",["kind"]],["groupBy",["kind"]],["orderBy","kind"]],["paginate",2,1]]',
    '["grouped-page-2",[["select",["kind"]],["groupBy",["kind"]],["orderBy","kind"]],["paginate",2,2]]',
    '["grouped-page-beyond",[["select",["kind"]],["groupBy",["kind"]],["orderBy","kind"]],["paginate",2,9]]',
    '["grouped-without-rows",[["select",["kind"]],["where","n",">",1000],["groupBy",["kind"]]],["paginate",2,1]]',
    '["grouped-with-limit",[["select",["kind"]],["groupBy",["kind"]],["orderBy","kind"],["limit",1],["offset",1]],["paginate",2,1]]',
    '["grouped-join",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["orderBy","parts.id"]],["paginate",3,1]]',
    '["grouped-join-selected",[["select",["items.kind"]],["join","parts","parts.item_id","=","items.id"],["groupBy",["items.kind"]],["orderBy","items.kind"]],["paginate",1,1]]',
    '["grouped-bindings",[["selectRaw","kind, sum(n * ?) as total",[10]],["where","n","<>",5],["groupBy",["kind"]],["havingRaw","sum(n * ?) > ?",[2,5]],["orderByRaw","sum(n * ?) desc",[3]]],["paginate",1,1]]',
    '["grouped-having-alias",[["selectRaw","kind, count(*) as items"],["groupBy",["kind"]],["having","items",">",1],["orderBy","kind"]],["paginate",1,2]]',
    '["having-aggregate",[["selectRaw","count(*) as items"],["havingRaw","count(*) > ?",[2]]],["paginate",2,1]]',
    '["grouped-distinct",[["select",["kind"]],["distinct"],["groupBy",["kind","n"]],["orderBy","kind"]],["paginate",2,1]]',

    // A page of distinct rows.
    '["distinct",[["select",["kind"]],["distinct"],["orderBy","kind"]],["paginate",2,1]]',
    '["distinct-raw",[["selectRaw","distinct kind"],["orderBy","kind"]],["paginate",2,1]]',

    // A page of a union.
    '["union",[["select",["id","kind"]],["where","kind","a"],["union",[["select",["id","kind"]],["where","n","<",6]]],["orderBy","id"]],["paginate",3,1]]',
    '["union-all",[["select",["id","kind"]],["where","kind","a"],["unionAll",[["select",["id","kind"]],["where","n","<",6]]],["orderBy","id"]],["paginate",3,2]]',
    '["union-one-column",[["select",["kind"]],["unionAll",[["select",["kind"]]]],["orderBy","kind"]],["paginate",5,1]]',
    '["union-with-limit",[["select",["id"]],["unionAll",[["select",["id"]]]],["orderBy","id"],["limit",3]],["paginate",5,1]]',
    '["union-limited-side",[["select",["id"]],["where","n","<",3],["unionAll",[["select",["id"]],["orderByDesc","n"],["limit",2]]],["orderBy","id"]],["paginate",3,1]]',
    '["union-grouped",[["select",["kind"]],["groupBy",["kind"]],["havingRaw","count(*) > ?",[1]],["unionAll",[["select",["kind"]],["distinct"],["where","n",">",4]]],["orderBy","kind"]],["paginate",2,1]]',

    // A locked page.
    '["locked",[["lockForUpdate"],["orderBy","id"]],["paginate",2,1]]',
    '["locked-shared",[["sharedLock"],["orderBy","id"]],["paginate",2,1]]',
    '["locked-grouped",[["select",["kind"]],["groupBy",["kind"]],["orderBy","kind"],["lockForUpdate"]],["paginate",2,1]]',

    // The aggregates of a grouped query, and of one with `having`.
    '["count-grouped",[["select",["kind"]],["groupBy",["kind"]]],["count"]]',
    '["count-grouped-ordered",[["select",["kind"]],["groupBy",["kind"]],["orderByDesc","kind"]],["count"]]',
    '["count-having",[["selectRaw","kind, sum(n) as total"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[5]]],["count"]]',
    '["count-having-without-rows",[["selectRaw","kind, sum(n) as total"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[500]]],["count"]]',
    '["sum-having",[["selectRaw","kind, sum(n) as total"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[5]]],["sum","total"]]',
    '["max-having",[["selectRaw","kind, sum(n) as total"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[5]]],["max","total"]]',
    '["sum-having-limited",[["selectRaw","kind, sum(n) as total"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[5]],["orderBy","kind"],["limit",1]],["sum","total"]]',
    '["sum-having-unselected",[["selectRaw","kind, count(*) as items"],["groupBy",["kind"]],["havingRaw","sum(n) > ?",[5]]],["sum","items.n"]]',

    '["sum-having-join",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["havingRaw","count(*) > ?",[0]]],["sum","item_id"]]',
    '["sum-having-join-raw",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["havingRaw","count(*) > ?",[0]]],["sum",{"raw":"item_id"}]]',
    '["sum-having-join-raw-ambiguous",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["havingRaw","count(*) > ?",[0]]],["sum",{"raw":"id"}]]',
    '["sum-having-join-raw-expression",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["havingRaw","count(*) > ?",[0]]],["sum",{"raw":"n * 2"}]]',
    '["count-having-join",[["join","parts","parts.item_id","=","items.id"],["groupBy",["items.id","parts.id"]],["havingRaw","count(*) > ?",[0]]],["count"]]',

    // The aggregates of a distinct query.
    '["count-distinct",[["select",["kind"]],["distinct"]],["count"]]',
    '["count-distinct-column",[["distinct"]],["count","kind"]]',

    // The aggregates of a union.
    '["count-union",[["select",["kind","n"]],["where","kind","a"],["unionAll",[["select",["kind","n"]],["where","n",">",9]]]],["count"]]',
    '["count-union-column",[["select",["kind","n"]],["where","kind","a"],["unionAll",[["select",["kind","n"]],["where","n",">",9]]]],["count","kind"]]',
    '["count-union-distinct-column",[["select",["kind","n"]],["distinct"],["where","kind","a"],["unionAll",[["select",["kind","n"]],["where","n",">",9]]]],["count","kind"]]',
    '["count-union-limited",[["select",["kind","n"]],["unionAll",[["select",["kind","n"]]]],["orderByDesc","n"],["limit",5]],["count"]]',
    '["count-union-ordered",[["select",["kind","n"]],["unionAll",[["select",["kind","n"]]]],["orderByDesc","n"]],["count"]]',
    '["sum-union-limited",[["select",["kind","n"]],["unionAll",[["select",["kind","n"]]]],["orderByDesc","n"],["limit",3],["offset",1]],["sum","n"]]',
    '["avg-union",[["select",["kind","n"]],["where","kind","a"],["unionAll",[["select",["kind","n"]],["where","n",">",9]]]],["avg","n"]]',
    '["min-union",[["select",["kind","n"]],["where","kind","b"],["unionAll",[["select",["kind","n"]],["where","n","<",3]]]],["min","n"]]',
];

function build($connection, array $calls)
{
    $builder = $connection->table('items');
    foreach ($calls as $call) {
        $method = array_shift($call);
        if ($method === 'union' || $method === 'unionAll') {
            $call = [build($connection, $call[0])];
        }
        $builder->{$method}(...$call);
    }

    return $builder;
}

function finish($builder, array $end): array
{
    $method = array_shift($end);
    if ($method === 'paginate') {
        $page = $builder->paginate(perPage: $end[0], page: $end[1]);

        return ['total' => $page->total(), 'data' => $page->items()];
    }

    $columns = array_map(fn ($column) => is_array($column) ? new Expression($column['raw']) : $column, $end);

    return ['value' => $builder->{$method}(...$columns)];
}

$sqlite = new SQLiteConnection(new PDO('sqlite::memory:', options: [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]));
$sqlite->statement('create table items (id integer primary key, kind text, n integer)');
$sqlite->statement('create table parts (id integer primary key, item_id integer)');
foreach ($items as [$id, $kind, $n]) {
    $sqlite->table('items')->insert(['id' => $id, 'kind' => $kind, 'n' => $n]);
}
foreach ($parts as [$id, $item]) {
    $sqlite->table('parts')->insert(['id' => $id, 'item_id' => $item]);
}

$flags = JSON_PRESERVE_ZERO_FRACTION | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR;
$rows = [];
foreach ($cases as $case) {
    [, $calls, $end] = json_decode($case, true, 512, JSON_THROW_ON_ERROR);
    $sql = [];
    foreach (['mysql' => MySqlGrammar::class, 'pgsql' => PostgresGrammar::class] as $name => $grammar) {
        $connection = new RecordingConnection(fn () => throw new RuntimeException('no database'), 'app', '', ['name' => 'app']);
        $connection->setQueryGrammar(new $grammar($connection));
        $connection->setPostProcessor(new Processor());
        finish(build($connection, $calls), $end);
        $sql[$name] = $connection->statements;
    }
    $sqlite->flushQueryLog();
    $sqlite->enableQueryLog();
    try {
        $outcome = finish(build($sqlite, $calls), $end);
    } catch (Throwable $e) {
        $outcome = ['error' => get_class($e)];
    }
    $sql['sqlite'] = array_map(fn ($entry) => [$entry['query'], $entry['bindings']], $sqlite->getQueryLog());
    $rows[] = substr($case, 0, -1).','.json_encode($sql, $flags).','.json_encode($outcome, $flags).']';
}

echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo '  "sqlite": '.json_encode($sqlite->getPdo()->getAttribute(PDO::ATTR_SERVER_VERSION)).",\n";
echo '  "items": '.json_encode($items).",\n";
echo '  "parts": '.json_encode($parts).",\n";
echo "  \"rows\": [\n";
echo '    '.implode(",\n    ", $rows)."\n";
echo "  ]\n}\n";
