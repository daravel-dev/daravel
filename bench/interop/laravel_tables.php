<?php

// The Laravel side of bench/interop/laravel_tables.sh: one step per run,
// against the installed framework. Uses only what every version from 8 to
// 13 has.

use Illuminate\Bus\Batchable;
use Illuminate\Bus\Queueable;
use Illuminate\Contracts\Queue\ShouldQueue;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Database\Eloquent\SoftDeletes;
use Illuminate\Foundation\Http\Middleware\PreventRequestsDuringMaintenance;
use Illuminate\Http\Request;
use Illuminate\Queue\InteractsWithQueue;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Bus;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\Facades\Schema;
use Illuminate\Support\Facades\URL;

require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';

// Fails until the table `runs` has a row of the side `mended`.
class TablesJob implements ShouldQueue
{
    use Batchable, InteractsWithQueue, Queueable;

    public function __construct(public int $n, public bool $fails = false)
    {
    }

    public function handle()
    {
        if ($this->fails && ! DB::table('runs')->where('side', 'mended')->exists()) {
            throw new RuntimeException("Laravel's job $this->n failed: é");
        }
        DB::table('runs')->insert(['side' => 'laravel', 'n' => $this->n]);
    }
}

// laravel/laravel 11 and up has no HasApiTokens on its user. The morph map
// keeps tokenable_type App\Models\User.
class TablesTokenUser extends App\Models\User
{
    use Laravel\Sanctum\HasApiTokens;

    protected $table = 'users';
}

class TablesNotification extends Illuminate\Notifications\Notification
{
    public function __construct(public array $data)
    {
    }

    public function via($notifiable)
    {
        return ['database'];
    }

    public function toArray($notifiable)
    {
        return $this->data;
    }
}

class TablesNote extends Model
{
    use SoftDeletes;

    protected $table = 'notes';

    protected $guarded = [];

    protected $casts = [
        'secret' => 'encrypted', 'secrets' => 'encrypted:array', 'options' => 'array',
        'done' => 'boolean', 'price' => 'decimal:2', 'due_at' => 'datetime', 'day' => 'date',
    ];
}

enum TablesLevel: string
{
    case Low = 'low';
    case High = 'high';
}

/** Rows of an application whose app.timezone is the first argument. */
class TablesVisit extends Model
{
    protected $table = 'visits';

    protected $guarded = [];

    public $timestamps = false;

    protected $casts = ['at' => 'datetime', 'day' => 'date', 'level' => TablesLevel::class];
}

$step = $argv[1];

if ($step === 'request') { // <uri> [cookie]: through the HTTP kernel.
    $app->booted(function () {
        Route::get('/signed/{name}', fn (Request $request) => URL::hasValidSignature($request, false) ? 'valid' : 'invalid');
        Route::get('/open', fn () => 'open');
        Route::get('/free/{page}', fn () => 'free');
    });
    parse_str(strtr($argv[3] ?? '', ['; ' => '&', '+' => '%2B']), $cookies);
    $response = $app->make(Illuminate\Contracts\Http\Kernel::class)
        ->handle(Request::create($argv[2], 'GET', [], $cookies, [], ['HTTP_ACCEPT' => 'application/json']));
    $set = array_map(fn ($cookie) => $cookie->getName().'='.rawurlencode($cookie->getValue()), $response->headers->getCookies());
    echo json_encode([
        'status' => $response->getStatusCode(),
        'retry' => $response->headers->get('retry-after'),
        'refresh' => $response->headers->get('refresh'),
        'cookies' => implode('; ', $set),
        'body' => $response->getContent(),
    ], JSON_UNESCAPED_SLASHES), "\n";
    exit(0);
}

$kernel = $app->make(Illuminate\Contracts\Console\Kernel::class);
$kernel->bootstrap();
$json = fn ($value) => json_encode($value, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES)."\n";
$user = fn () => App\Models\User::find(7);

switch ($step) {
    case 'artisan': // <command and its arguments>: its exit code and output.
        // The options of the command line are read again by some commands.
        $_SERVER['argv'] = array_merge(['artisan'], array_slice($argv, 2));
        $open = fn () => new class($app) extends PreventRequestsDuringMaintenance
        {
            protected $except = ['/free/*'];
        };
        // Up to Laravel 10 the command asks the application's own.
        $app->bind(PreventRequestsDuringMaintenance::class, $open);
        $app->bind('App\Http\Middleware\PreventRequestsDuringMaintenance', $open);
        $output = new Symfony\Component\Console\Output\BufferedOutput;
        $code = $kernel->handle(new Symfony\Component\Console\Input\ArgvInput($_SERVER['argv']), $output);
        echo "exit=$code ", preg_replace('/\s+/', ' ', $output->fetch()), "\n";
        break;

    case 'setup': // The framework's own tables, as an application makes them.
        // What `install:api` does, which would ask Composer for Sanctum: from
        // Laravel 11 on the migration gets the date of today. Before, Sanctum's
        // is migrated where it is, or the application has it already.
        if (version_compare(app()->version(), '11', '>=')) {
            Artisan::call('vendor:publish', ['--tag' => 'sanctum-migrations']);
        }
        foreach (['queue:table' => 'jobs', 'queue:batches-table' => 'job_batches', 'cache:table' => 'cache', 'notifications:table' => 'notifications'] as $command => $table) {
            $made = array_filter(glob('/app/database/migrations/*.php'), fn ($file) => str_contains(file_get_contents($file), "create('$table'"));
            if (! $made) {
                Artisan::call($command);
            }
        }
        Artisan::call('migrate', ['--force' => true]);
        Schema::create('runs', fn ($t) => [$t->id(), $t->string('side'), $t->integer('n')]);
        Schema::create('notes', fn ($t) => [
            $t->id(), $t->string('title'), $t->text('secret')->nullable(), $t->text('secrets')->nullable(),
            $t->text('options')->nullable(), $t->boolean('done')->default(false), $t->decimal('price')->nullable(),
            $t->dateTime('due_at')->nullable(), $t->date('day')->nullable(), $t->timestamps(), $t->softDeletes(),
        ]);
        Schema::create('visits', fn ($t) => [
            $t->id(), $t->string('side'), $t->dateTime('at'), $t->date('day'), $t->string('level'),
        ]);
        DB::table('users')->insert(['id' => 7, 'name' => 'Ana', 'email' => 'ana@example.com', 'password' => 'x']);
        echo app()->version(), ' PHP ', PHP_VERSION, "\n";
        break;

    case 'rows': // <sql>: the rows of a query.
        echo $json(DB::select($argv[2]));
        break;

    case 'run': // <sql>
        echo $json(DB::affectingStatement($argv[2]));
        break;

    case 'token-write':
    case 'token-read': // <plain token>
        Illuminate\Database\Eloquent\Relations\Relation::morphMap([App\Models\User::class => TablesTokenUser::class]);
        if ($step === 'token-write') {
            echo $json(['plain' => TablesTokenUser::find(7)->createToken('phone', ['posts:read'])->plainTextToken]);
            break;
        }
        // Sanctum's own guard, as `auth:sanctum` runs it for a bearer token.
        $guard = new Laravel\Sanctum\Guard(app('auth'), null, null);
        $found = $guard(Request::create('/', 'GET', [], [], [], ['HTTP_AUTHORIZATION' => 'Bearer '.$argv[2]]));
        echo $json(['user' => $found?->id, 'can' => $found?->tokenCan('posts:read'), 'cannot' => $found?->tokenCan('posts:write')]);
        break;

    case 'push': // <n> [seconds it waits]
        dispatch((new TablesJob((int) $argv[2]))->delay((int) ($argv[3] ?? 0)));
        echo "pushed\n";
        break;

    case 'push-failing': // <n>
        dispatch(new TablesJob((int) $argv[2], true));
        echo "pushed\n";
        break;

    case 'batches': // One that ended two days ago, and one that has not.
        $old = Bus::batch([new TablesJob(90)])->name('old')->dispatch();
        $open = Bus::batch([new TablesJob(91)])->name('open')->dispatch();
        $ago = now()->subDays(2)->getTimestamp();
        DB::table('job_batches')->where('id', $old->id)->update(['pending_jobs' => 0, 'created_at' => $ago, 'finished_at' => $ago]);
        DB::table('jobs')->where('payload', 'like', '%TablesJob%')->delete();
        echo "made\n";
        break;

    case 'batch': // <name>: as Laravel reads it.
        $id = DB::table('job_batches')->where('name', $argv[2])->value('id');
        echo $json($id ? Bus::findBatch($id)->toArray() : null);
        break;

    case 'lock': // <seconds>
        $lock = Cache::lock('report', (int) $argv[2]);
        echo $json(['got' => $lock->get(), 'owner' => $lock->owner()]);
        break;

    case 'unlock': // <owner>
        echo $json(['released' => Cache::restoreLock('report', $argv[2])->release()]);
        break;

    case 'cache-put':
        Cache::put('visits', 41, 600);
        echo $json(['visits' => Cache::increment('visits')]);
        break;

    case 'cache-get':
        echo $json(['visits' => Cache::get('visits')]);
        break;

    case 'notify':
        $user()->notify(new TablesNotification(['from' => 'Laravel', 'n' => 1.5, 'text' => 'é/']));
        $user()->notify(new TablesNotification([]));
        echo "sent\n";
        break;

    case 'notifications':
        echo $json($user()->notifications->sortBy('type')->values()->map(fn ($one) => ['type' => $one->type, 'data' => $one->data, 'read' => $one->read()]));
        break;

    case 'sign': // <seconds until it expires, or 0>
        Route::get('/signed/{name}', fn () => '')->name('signed');
        Route::getRoutes()->refreshNameLookups();
        $parameters = ['name' => 'a b', 'q' => 'é & +', 'list' => ['x', 'y z']];
        echo $argv[2] === '0'
            ? URL::signedRoute('signed', $parameters, null, false)
            : URL::temporarySignedRoute('signed', now()->addSeconds((int) $argv[2]), $parameters, false), "\n";
        break;

    case 'note-write':
        $note = TablesNote::create([
            'title' => 'L', 'secret' => 'rahasia é', 'secrets' => ['a' => 1, 'b' => ['c']], 'options' => ['x' => null, 'y' => 'é/'],
            'done' => true, 'price' => '12.5', 'due_at' => '2026-03-01 08:09:10', 'day' => '2026-03-02',
        ]);
        TablesNote::create(['title' => 'L deleted'])->delete();
        echo $json(['id' => $note->id]);
        break;

    case 'note-read': // <title>
        $note = TablesNote::where('title', $argv[2])->first();
        echo $json($note ? collect($note->toArray())->except(['id', 'created_at', 'updated_at']) : null);
        break;

    case 'note-restore': // <title>
        echo $json(['restored' => TablesNote::onlyTrashed()->where('title', $argv[2])->first()?->restore()]);
        break;

    case 'visits': // <app.timezone> <side> [times, to write them]
        date_default_timezone_set($argv[2]);
        foreach (array_filter(explode(',', $argv[4] ?? '')) as $time) {
            $at = Illuminate\Support\Carbon::parse($time)->timezone($argv[2]);
            TablesVisit::create(['side' => $argv[3], 'at' => $at, 'day' => $at, 'level' => TablesLevel::High]);
        }
        echo $json(TablesVisit::where('side', $argv[3])->orderBy('id')->get(['at', 'day', 'level']));
        break;

    case 'page': // [cursor]: two notes a page, by a date and the id.
        $page = DB::table('pages')->orderBy('day', 'desc')->orderBy('id')
            ->cursorPaginate(2, ['*'], 'cursor', isset($argv[2]) ? Illuminate\Pagination\Cursor::fromEncoded($argv[2]) : null);
        echo $json([
            'ids' => collect($page->items())->pluck('id'),
            'next' => $page->nextCursor()?->encode(), 'previous' => $page->previousCursor()?->encode(),
        ]);
        break;

    default:
        throw new InvalidArgumentException($step);
}
