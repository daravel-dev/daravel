<?php

// Writes the golden for what the paginators make of the page number, the
// page size and the cursor they are given: `paginate`, `simplePaginate`
// and `cursorPaginate` of a query builder and of an Eloquent model, with
// the request's `page` and `cursor` resolved as an application resolves
// them (`PaginationState::resolveUsing`).
//
//   php laravel_pagination_edges.php <path to vendor/autoload.php> > laravel_pagination_edges.json
//
// This is the paginator alone. The request is given to it as it is: none
// of an application's HTTP middleware runs, and a middleware may change a
// value before the paginator reads it (the default `TrimStrings` trims it,
// NUL, form feed and no-break space included). `PaginationState` reads
// `$request->input()`, which also holds the body; the cases put `page` and
// `cursor` in the query string.
//
// No database is used: the connection records each statement with its
// bindings and answers with the rows the case gives, in order. Every case
// runs with the MySQL, the PostgreSQL and the SQLite grammar.
//
// A row is [id, api, method, orders, perPage, page, query, answers, sql,
// outcome]:
// - api: `builder` is `DB::table('posts')`, `model` an Eloquent model of
//   that table;
// - orders: the `orderBy` calls, [column, direction] each;
// - perPage, page: the arguments the code passes, null for none;
// - query: the query string of the request. `page` is written as it is;
//   `page_encoded` is the value of `page` as the query string holds it,
//   already percent-encoded (a control character or one outside ASCII, so
//   that this file stays ASCII); `page[]` is `page` sent as an array;
//   `cursor` is the text that is base64-encoded as `Cursor::encode()` does
//   it, with a backtick for each double quote; `cursor_raw` is the value
//   of `cursor` itself;
// - answers: the rows of each statement, in order (none left: no rows).
//   A first page of `paginate` that is not full holds as many rows as its
//   count says, as a database answers: Daravel does not count one. For a
//   page size below 1 the one row is what a page of 1, Daravel's, reads;
// - sql: per grammar, the statements that ran, [sql, bindings] each;
// - outcome: {"page": toArray()} of the paginator, or {"error": [class,
//   message]} of what was thrown.
//
// A case below is the row without `sql` and `outcome`, as JSON: the inputs
// are printed as they are written here, so the file can be compared with
// this list line by line. No case holds a single quote or a backslash.

use Illuminate\Container\Container;
use Illuminate\Database\Connection;
use Illuminate\Database\ConnectionResolver;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Query\Grammars\MySqlGrammar;
use Illuminate\Database\Query\Grammars\PostgresGrammar;
use Illuminate\Database\Query\Grammars\SQLiteGrammar;
use Illuminate\Database\Query\Processors\Processor;
use Illuminate\Http\Request;
use Illuminate\Pagination\PaginationState;
use Illuminate\Translation\ArrayLoader;
use Illuminate\Translation\Translator;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_pagination_edges.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

// A connection without a database: `select` records the statement and
// answers with the next rows of the case, as objects, as PDO gives them.
class RecordingConnection extends Connection
{
    public array $statements = [];

    public array $answers = [];

    public function select($query, $bindings = [], $useReadPdo = true, array $fetchUsing = [])
    {
        $this->statements[] = [$query, array_values($bindings)];

        return array_map(fn ($row) => (object) $row, array_shift($this->answers) ?? []);
    }

    public function statement($query, $bindings = [])
    {
        $this->statements[] = [$query, array_values($bindings)];

        return true;
    }

    public function affectingStatement($query, $bindings = [])
    {
        $this->statements[] = [$query, array_values($bindings)];

        return 0;
    }
}

class EdgePost extends Model
{
    protected $table = 'posts';

    public $timestamps = false;

    protected $guarded = [];
}

$cases = [
    // The page number of the request, with the default page size: a page,
    // page 1 for what is no page number, a page far beyond the last one.
    '["builder-paginate-page-1","builder","paginate",[["id","asc"]],null,null,{"page":"1"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-0","builder","paginate",[["id","asc"]],null,null,{"page":"0"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page--1","builder","paginate",[["id","asc"]],null,null,{"page":"-1"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-abc","builder","paginate",[["id","asc"]],null,null,{"page":"abc"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-1.5","builder","paginate",[["id","asc"]],null,null,{"page":"1.5"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-2","builder","paginate",[["id","asc"]],null,null,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-page-1000000","builder","paginate",[["id","asc"]],null,null,{"page":"1000000"},[[{"aggregate":40}],[]]]',
    '["builder-paginate-page-9223372036854775807","builder","paginate",[["id","asc"]],null,null,{"page":"9223372036854775807"},[[{"aggregate":40}],[]]]',
    '["builder-paginate-page-30-digits","builder","paginate",[["id","asc"]],null,null,{"page":"123456789012345678901234567890"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-none","builder","paginate",[["id","asc"]],null,null,{},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-simplePaginate-page-1","builder","simplePaginate",[["id","asc"]],null,null,{"page":"1"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-0","builder","simplePaginate",[["id","asc"]],null,null,{"page":"0"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page--1","builder","simplePaginate",[["id","asc"]],null,null,{"page":"-1"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-abc","builder","simplePaginate",[["id","asc"]],null,null,{"page":"abc"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-1.5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"1.5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-2","builder","simplePaginate",[["id","asc"]],null,null,{"page":"2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-1000000","builder","simplePaginate",[["id","asc"]],null,null,{"page":"1000000"},[[]]]',
    '["builder-simplePaginate-page-9223372036854775807","builder","simplePaginate",[["id","asc"]],null,null,{"page":"9223372036854775807"},[[]]]',
    '["builder-simplePaginate-page-30-digits","builder","simplePaginate",[["id","asc"]],null,null,{"page":"123456789012345678901234567890"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-none","builder","simplePaginate",[["id","asc"]],null,null,{},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-paginate-page-1","model","paginate",[["id","asc"]],null,null,{"page":"1"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["model-paginate-page-abc","model","paginate",[["id","asc"]],null,null,{"page":"abc"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["model-paginate-page-2","model","paginate",[["id","asc"]],null,null,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-paginate-page-9223372036854775807","model","paginate",[["id","asc"]],null,null,{"page":"9223372036854775807"},[[{"aggregate":40}],[]]]',
    '["model-paginate-page-30-digits","model","paginate",[["id","asc"]],null,null,{"page":"123456789012345678901234567890"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["model-simplePaginate-page-1","model","simplePaginate",[["id","asc"]],null,null,{"page":"1"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-simplePaginate-page--1","model","simplePaginate",[["id","asc"]],null,null,{"page":"-1"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-simplePaginate-page-1000000","model","simplePaginate",[["id","asc"]],null,null,{"page":"1000000"},[[]]]',

    // What a request can write where a page number belongs: other ways of
    // writing a number, signs, spaces around it, a digit of another script,
    // no value, and an array.
    '["builder-paginate-page-0x10","builder","paginate",[["id","asc"]],null,null,{"page":"0x10"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-010","builder","paginate",[["id","asc"]],null,null,{"page":"010"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-plus-5","builder","paginate",[["id","asc"]],null,null,{"page":"+5"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-page-space-5","builder","paginate",[["id","asc"]],null,null,{"page":" 5"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-page-5-space","builder","paginate",[["id","asc"]],null,null,{"page":"5 "},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-page-minus-0","builder","paginate",[["id","asc"]],null,null,{"page":"-0"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-1e2","builder","paginate",[["id","asc"]],null,null,{"page":"1e2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-5.0","builder","paginate",[["id","asc"]],null,null,{"page":"5.0"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-arabic-indic-3","builder","paginate",[["id","asc"]],null,null,{"page_encoded":"%D9%A3"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-0b11","builder","paginate",[["id","asc"]],null,null,{"page":"0b11"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-0o7","builder","paginate",[["id","asc"]],null,null,{"page":"0o7"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-5_0","builder","paginate",[["id","asc"]],null,null,{"page":"5_0"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-empty","builder","paginate",[["id","asc"]],null,null,{"page":""},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-page-array","builder","paginate",[["id","asc"]],null,null,{"page[]":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-simplePaginate-page-0x10","builder","simplePaginate",[["id","asc"]],null,null,{"page":"0x10"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-010","builder","simplePaginate",[["id","asc"]],null,null,{"page":"010"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"+5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-space-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":" 5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-space","builder","simplePaginate",[["id","asc"]],null,null,{"page":"5 "},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-minus-0","builder","simplePaginate",[["id","asc"]],null,null,{"page":"-0"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-1e2","builder","simplePaginate",[["id","asc"]],null,null,{"page":"1e2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5.0","builder","simplePaginate",[["id","asc"]],null,null,{"page":"5.0"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-arabic-indic-3","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%D9%A3"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-0b11","builder","simplePaginate",[["id","asc"]],null,null,{"page":"0b11"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-0o7","builder","simplePaginate",[["id","asc"]],null,null,{"page":"0o7"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5_0","builder","simplePaginate",[["id","asc"]],null,null,{"page":"5_0"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-empty","builder","simplePaginate",[["id","asc"]],null,null,{"page":""},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-array","builder","simplePaginate",[["id","asc"]],null,null,{"page[]":"2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    // More of the same for simplePaginate: a tab, a line feed, a vertical
    // tab, a carriage return, a NUL, a form feed and a no-break space on
    // each side of a number, a full-width digit, a space inside, signs
    // alone, doubled and before a zero, and the numbers next to 64 bits.
    '["builder-simplePaginate-page-tab-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%095"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-tab","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%09"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-line-feed-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%0A5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-line-feed","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%0A"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-vertical-tab-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%0B5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-vertical-tab","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%0B"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-carriage-return-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%0D5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-carriage-return","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%0D"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-mixed-spaces-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%20%095%0D%0A"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-nul-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%005"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-nul","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%00"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-form-feed-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%0C5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-form-feed","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"5%0C"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-no-break-space-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%C2%A05"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-full-width-5","builder","simplePaginate",[["id","asc"]],null,null,{"page_encoded":"%EF%BC%95"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-5-space-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"5 5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-only-space","builder","simplePaginate",[["id","asc"]],null,null,{"page":" "},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus-0","builder","simplePaginate",[["id","asc"]],null,null,{"page":"+0"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-minus-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"-5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus-minus-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"+-5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus-plus-5","builder","simplePaginate",[["id","asc"]],null,null,{"page":"++5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus","builder","simplePaginate",[["id","asc"]],null,null,{"page":"+"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-minus","builder","simplePaginate",[["id","asc"]],null,null,{"page":"-"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-plus-05","builder","simplePaginate",[["id","asc"]],null,null,{"page":"+05"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-00","builder","simplePaginate",[["id","asc"]],null,null,{"page":"00"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-9223372036854775808","builder","simplePaginate",[["id","asc"]],null,null,{"page":"9223372036854775808"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-page-minus-9223372036854775808","builder","simplePaginate",[["id","asc"]],null,null,{"page":"-9223372036854775808"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',

    // The page passed by the code, beside a request for page 2: 0 reads the
    // request, a negative number is page 1.
    '["builder-paginate-arg-page-0","builder","paginate",[["id","asc"]],null,0,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-arg-page--1","builder","paginate",[["id","asc"]],null,-1,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"},{"id":6,"title":"f"},{"id":7,"title":"g"},{"id":8,"title":"h"},{"id":9,"title":"i"},{"id":10,"title":"j"},{"id":11,"title":"k"},{"id":12,"title":"l"},{"id":13,"title":"m"},{"id":14,"title":"n"},{"id":15,"title":"o"}]]]',
    '["builder-paginate-arg-page-3","builder","paginate",[["id","asc"]],null,3,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-arg-page-0","builder","simplePaginate",[["id","asc"]],null,0,{"page":"2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-arg-page--1","builder","simplePaginate",[["id","asc"]],null,-1,{"page":"2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-paginate-arg-page-0","model","paginate",[["id","asc"]],null,0,{"page":"2"},[[{"aggregate":40}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-simplePaginate-arg-page--1","model","simplePaginate",[["id","asc"]],null,-1,{"page":"2"},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',

    // A first page that is not full, and one without rows.
    '["builder-paginate-first-page-short","builder","paginate",[["id","asc"]],null,null,{},[[{"aggregate":2}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["model-paginate-first-page-short","model","paginate",[["id","asc"]],null,null,{},[[{"aggregate":2}],[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-paginate-first-page-empty","builder","paginate",[["id","asc"]],null,null,{},[[{"aggregate":0}],[]]]',
    '["model-paginate-first-page-empty","model","paginate",[["id","asc"]],null,null,{},[[{"aggregate":0}],[]]]',
    // The page size passed by the code: 1, 0, a negative number, the largest
    // integer.
    '["builder-paginate-per-page-1","builder","paginate",[["id","asc"]],1,null,{},[[{"aggregate":3}],[{"id":1,"title":"a"}]]]',
    '["builder-paginate-per-page-0","builder","paginate",[["id","asc"]],0,null,{},[[{"aggregate":3}],[{"id":1,"title":"a"}]]]',
    '["builder-paginate-per-page--5","builder","paginate",[["id","asc"]],-5,null,{},[[{"aggregate":3}],[{"id":1,"title":"a"}]]]',
    '["builder-paginate-per-page-largest","builder","paginate",[["id","asc"]],9223372036854775807,null,{},[[{"aggregate":1}],[{"id":1,"title":"a"}]]]',
    '["builder-simplePaginate-per-page-1","builder","simplePaginate",[["id","asc"]],1,null,{},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-simplePaginate-per-page-0","builder","simplePaginate",[["id","asc"]],0,null,{},[[{"id":1,"title":"a"}]]]',
    '["builder-simplePaginate-per-page--5","builder","simplePaginate",[["id","asc"]],-5,null,{},[[{"id":1,"title":"a"}]]]',
    '["builder-simplePaginate-per-page-largest","builder","simplePaginate",[["id","asc"]],9223372036854775807,null,{},[[{"id":1,"title":"a"}]]]',
    '["builder-cursorPaginate-per-page-1","builder","cursorPaginate",[["id","asc"]],1,null,{},[[{"id":1,"title":"a"},{"id":2,"title":"b"}]]]',
    '["builder-cursorPaginate-per-page-0","builder","cursorPaginate",[["id","asc"]],0,null,{},[[{"id":1,"title":"a"}]]]',
    '["builder-cursorPaginate-per-page--5","builder","cursorPaginate",[["id","asc"]],-5,null,{},[[{"id":1,"title":"a"}]]]',
    '["builder-cursorPaginate-per-page-largest","builder","cursorPaginate",[["id","asc"]],9223372036854775807,null,{},[[{"id":1,"title":"a"}]]]',
    '["model-paginate-per-page-0","model","paginate",[["id","asc"]],0,null,{},[[{"aggregate":1}],[{"id":1,"title":"a"}]]]',
    '["model-simplePaginate-per-page-0","model","simplePaginate",[["id","asc"]],0,null,{},[[{"id":1,"title":"a"}]]]',
    '["model-cursorPaginate-per-page-0","model","cursorPaginate",[["id","asc"]],0,null,{},[[{"id":1,"title":"a"}]]]',
    '["model-paginate-per-page--5","model","paginate",[["id","asc"]],-5,null,{},[[{"aggregate":3}],[{"id":1,"title":"a"}]]]',

    // Cursors over one ascending column, two rows a page: none, the next
    // pages, the previous ones.
    '["builder-cursor-none","builder","cursorPaginate",[["id","asc"]],2,null,{},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-next","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-next-last","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:4,`_pointsToNextItems`:true}"},[[{"id":5,"title":"e"}]]]',
    '["builder-cursor-previous","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:false}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["builder-cursor-previous-first","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:3,`_pointsToNextItems`:false}"},[[{"id":2,"title":"b"},{"id":1,"title":"a"}]]]',
    // A null for the column.
    '["builder-cursor-null-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:null,`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-null-value-previous","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:null,`_pointsToNextItems`:false}"},[[{"id":2,"title":"b"},{"id":1,"title":"a"}]]]',
    // What is no cursor: not base64, not JSON, a list, a scalar, empty.
    '["builder-cursor-not-base64","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor_raw":"!!!"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-empty","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor_raw":""},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-not-json","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"not json"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-json-list","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"[1,2]"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-json-number","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"5"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-json-string","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"`x`"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-json-null","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"null"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    // An object without the column, and with one more.
    '["builder-cursor-missing-column","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`other`:1,`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-extra-column","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2,`extra`:9,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    // A value that is a list, a map, a bool, a float, a word, a long
    // string, a number beyond 64 bits.
    '["builder-cursor-list-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:[2,6],`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-empty-list-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:[],`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-map-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:{`a`:2},`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-true-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:true,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-false-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:false,`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-float-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2.5,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-word-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:`abc`,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-long-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:`aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa`,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-huge-number-value","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:99999999999999999999,`_pointsToNextItems`:true}"},[[]]]',
    // The direction: missing, and values that are no bool.
    '["builder-cursor-no-direction","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-direction-yes","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2,`_pointsToNextItems`:`yes`}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-direction-string-0","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:`0`}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["builder-cursor-direction-empty-string","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:``}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["builder-cursor-direction-0","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:0}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["builder-cursor-direction-1","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2,`_pointsToNextItems`:1}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["builder-cursor-direction-null","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:null}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["builder-cursor-direction-empty-list","builder","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:[]}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',

    // One descending column.
    '["builder-cursor-desc-none","builder","cursorPaginate",[["id","desc"]],2,null,{},[[{"id":5,"title":"e"},{"id":4,"title":"d"},{"id":3,"title":"c"}]]]',
    '["builder-cursor-desc-next","builder","cursorPaginate",[["id","desc"]],2,null,{"cursor":"{`id`:4,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":2,"title":"b"},{"id":1,"title":"a"}]]]',
    '["builder-cursor-desc-previous","builder","cursorPaginate",[["id","desc"]],2,null,{"cursor":"{`id`:3,`_pointsToNextItems`:false}"},[[{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',

    // Two columns, the first ascending and the second descending.
    '["builder-cursor-two-none","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
    '["builder-cursor-two-next","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:7,`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":8,"title":"c"},{"id":6,"title":"c"}]]]',
    '["builder-cursor-two-previous","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:7,`_pointsToNextItems`:false}"},[[{"id":9,"title":"a"}]]]',
    // A null for the first column, the second, both; the cursor a page
    // issues for a row that holds null.
    '["builder-cursor-two-null-first","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:null,`id`:7,`_pointsToNextItems`:true}"},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
    '["builder-cursor-two-null-first-previous","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:null,`id`:7,`_pointsToNextItems`:false}"},[[{"id":9,"title":"a"}]]]',
    '["builder-cursor-two-null-second","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:null,`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":8,"title":"c"},{"id":6,"title":"c"}]]]',
    '["builder-cursor-two-null-both","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:null,`id`:null,`_pointsToNextItems`:true}"},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
    '["builder-cursor-two-none-null-row","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{},[[{"id":9,"title":null},{"id":7,"title":null},{"id":3,"title":"a"}]]]',
    // Without one of the columns, with one more, with a list.
    '["builder-cursor-two-missing-second","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`_pointsToNextItems`:true}"},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
    '["builder-cursor-two-missing-first","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`id`:7,`_pointsToNextItems`:true}"},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
    '["builder-cursor-two-extra-column","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:7,`extra`:9,`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":8,"title":"c"},{"id":6,"title":"c"}]]]',
    '["builder-cursor-two-list-second","builder","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:[7],`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":8,"title":"c"},{"id":6,"title":"c"}]]]',
    // Both columns descending.
    '["builder-cursor-two-desc-next","builder","cursorPaginate",[["title","desc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:7,`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":9,"title":"a"}]]]',

    // The same through an Eloquent model.
    '["model-cursor-none","model","cursorPaginate",[["id","asc"]],2,null,{},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["model-cursor-next","model","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:2,`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["model-cursor-previous","model","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:5,`_pointsToNextItems`:false}"},[[{"id":4,"title":"d"},{"id":3,"title":"c"},{"id":2,"title":"b"}]]]',
    '["model-cursor-null-value","model","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:null,`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["model-cursor-missing-column","model","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`other`:1,`_pointsToNextItems`:true}"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["model-cursor-list-value","model","cursorPaginate",[["id","asc"]],2,null,{"cursor":"{`id`:[2,6],`_pointsToNextItems`:true}"},[[{"id":3,"title":"c"},{"id":4,"title":"d"},{"id":5,"title":"e"}]]]',
    '["model-cursor-not-base64","model","cursorPaginate",[["id","asc"]],2,null,{"cursor_raw":"!!!"},[[{"id":1,"title":"a"},{"id":2,"title":"b"},{"id":3,"title":"c"}]]]',
    '["model-cursor-two-next","model","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:`b`,`id`:7,`_pointsToNextItems`:true}"},[[{"id":3,"title":"b"},{"id":8,"title":"c"},{"id":6,"title":"c"}]]]',
    '["model-cursor-two-null-first","model","cursorPaginate",[["title","asc"],["id","desc"]],2,null,{"cursor":"{`title`:null,`id`:7,`_pointsToNextItems`:true}"},[[{"id":9,"title":"a"},{"id":7,"title":"b"},{"id":3,"title":"b"}]]]',
];

// The labels of the previous and next links are translation lines
// (`pagination.previous`, `pagination.next`): the framework's English ones.
$lines = require dirname($autoload).'/laravel/framework/src/Illuminate/Translation/lang/en/pagination.php';
$loader = new ArrayLoader();
$loader->addMessages('en', 'pagination', $lines);
$app = Container::getInstance();
$app->instance('translator', new Translator($loader, 'en'));

// The page, the cursor and the path come from the request, as in an
// application.
PaginationState::resolveUsing($app);

$grammars = [
    'mysql' => fn ($connection) => new MySqlGrammar($connection),
    'pgsql' => fn ($connection) => new PostgresGrammar($connection),
    'sqlite' => fn ($connection) => new SQLiteGrammar($connection),
];

// The query string of a case; see the notes at the top.
function edgeQueryString(array $query): string
{
    $parts = [];
    foreach ($query as $key => $value) {
        if ($key === 'cursor') {
            $encoded = base64_encode(str_replace('`', '"', $value));
            $parts[] = 'cursor='.str_replace(['+', '/', '='], ['-', '_', ''], $encoded);
        } elseif ($key === 'cursor_raw') {
            $parts[] = 'cursor='.rawurlencode($value);
        } elseif ($key === 'page_encoded') {
            $parts[] = 'page='.$value;
        } else {
            $parts[] = $key.'='.rawurlencode($value);
        }
    }

    return $parts === [] ? '' : '?'.implode('&', $parts);
}

$flags = JSON_PRESERVE_ZERO_FRACTION | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR;
$rows = [];
foreach ($cases as $case) {
    [$id, $api, $method, $orders, $perPage, $page, $query, $answers] = json_decode($case, true, 512, JSON_THROW_ON_ERROR);
    $sql = [];
    $outcomes = [];
    foreach ($grammars as $name => $grammar) {
        $connection = new RecordingConnection(fn () => throw new RuntimeException('no database'), 'app', '', ['name' => 'app']);
        $connection->setQueryGrammar($grammar($connection));
        $connection->setPostProcessor(new Processor());
        $connection->answers = $answers;
        $resolver = new ConnectionResolver(['app' => $connection]);
        $resolver->setDefaultConnection('app');
        Model::setConnectionResolver($resolver);
        $app->instance('request', Request::create('http://localhost/api/posts'.edgeQueryString($query), 'GET'));

        $builder = $api === 'model' ? EdgePost::query() : $connection->table('posts');
        foreach ($orders as [$column, $direction]) {
            $builder->orderBy($column, $direction);
        }
        // Only the arguments the case gives are passed, by name.
        $arguments = $perPage === null ? [] : ['perPage' => $perPage];
        if ($method !== 'cursorPaginate') {
            $arguments['page'] = $page;
        }
        try {
            $outcome = ['page' => $builder->{$method}(...$arguments)->toArray()];
        } catch (Throwable $e) {
            $outcome = ['error' => [get_class($e), $e->getMessage()]];
        }
        $sql[$name] = $connection->statements;
        $outcomes[$name] = json_encode($outcome, $flags);
    }
    if (count(array_unique($outcomes)) !== 1) {
        fwrite(STDERR, "the outcome of $id differs between the grammars:\n".implode("\n", $outcomes)."\n");
        exit(1);
    }
    // The case as written, then the statements and the outcome.
    $rows[] = substr($case, 0, -1).','.json_encode($sql, $flags).','.$outcomes['mysql'].']';
}

echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo "  \"rows\": [\n";
foreach ($rows as $i => $row) {
    echo '    '.$row.($i + 1 < count($rows) ? ',' : '')."\n";
}
echo "  ]\n}\n";
