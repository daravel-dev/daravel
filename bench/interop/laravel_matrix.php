<?php

// The Laravel side of bench/interop/laravel_matrix.sh: one step per run,
// against the installed framework. Uses only what every version from 8 to
// 13 has.

use Illuminate\Cookie\CookieValuePrefix;
use Illuminate\Database\Eloquent\Model;
use Illuminate\Http\Request;
use Illuminate\Pagination\LengthAwarePaginator;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Cookie;
use Illuminate\Support\Facades\Crypt;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Hash;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\Facades\Schema;

require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';

class Exam extends Model
{
    public $timestamps = false;

    protected $casts = ['price' => 'decimal:2', 'ratio' => 'decimal:3'];
}

// The token steps: laravel/sanctum is installed in every image (11 and up
// do not ship it), but laravel/laravel 11+ users have no HasApiTokens.
// This subclass has it, and the morph map keeps tokenable_type the
// skeleton's App\Models\User, which is what Daravel writes.
if (trait_exists(Laravel\Sanctum\HasApiTokens::class)) {
    class MatrixTokenUser extends App\Models\User
    {
        use Laravel\Sanctum\HasApiTokens;

        protected $table = 'users';
    }
}

// The JWT steps: tymon/jwt-auth ^2.2 where its constraints allow. The user
// model implements JWTSubject; with lock_subject (the default) its class
// name is what `prv` hashes, on both sides.
if (interface_exists(Tymon\JWTAuth\Contracts\JWTSubject::class)) {
    class MatrixJwtUser extends App\Models\User implements Tymon\JWTAuth\Contracts\JWTSubject
    {
        protected $table = 'users';

        public function getJWTIdentifier()
        {
            return $this->getKey();
        }

        public function getJWTCustomClaims()
        {
            return [];
        }
    }
}

$step = $argv[1];
$cookie = 'interop_session';
$login = 'login_web_'.sha1(Illuminate\Auth\SessionGuard::class);

if ($step === 'wire') {
    $app->booted(function () {
        Route::post('/wire/validate', function (Request $request) {
            $request->validate([
                'email' => 'required|email',
                'name' => 'required|min:3',
                'age' => 'integer',
            ]);

            return ['ok' => true];
        });
        Route::post('/wire/terms', function (Request $request) {
            $request->validate([
                'tos' => 'accepted',
                'paid_tos' => 'accepted_if:plan,paid,gold',
                'ads' => 'declined',
                'calls' => 'declined_if:plan,paid',
            ]);

            return ['ok' => true];
        });
        Route::get('/wire/model', function () {
            $exam = (new Exam)->forceFill(['id' => 1, 'price' => '12.5', 'ratio' => '0.1255']);
            $exam->setRelation('tipeUjian', (new Exam)->forceFill(['id' => 2, 'price' => '0.125', 'ratio' => 3]));
            $exam->setRelation('jenisSoal', null);

            return response()->json($exam);
        });
        Route::get('/wire/paginator', fn () => response()->json(
            new LengthAwarePaginator([1, 2], 30, 15, 2, ['path' => 'http://localhost/items'])
        ));
        Route::bind('user', fn () => abort(404));
        Route::get('/wire/bound/{user}', fn () => 'x')
            ->middleware(['auth', Illuminate\Routing\Middleware\SubstituteBindings::class]);
    });
    $kernel = $app->make(Illuminate\Contracts\Http\Kernel::class);
    $server = ['HTTP_ACCEPT' => 'application/json', 'CONTENT_TYPE' => 'application/json'];
    $result = [];
    foreach ([
        ['POST', '/wire/validate', json_encode(['email' => 'x', 'age' => 'a'])],
        ['GET', '/wire/nope', null],
        ['GET', '/wire/validate', null],
        ['POST', '/wire/terms', json_encode(['plan' => 'gold', 'tos' => 'no', 'ads' => 'yes'])],
        ['GET', '/wire/model', null],
        ['GET', '/wire/paginator', null],
        ['GET', '/wire/bound/7', null],
    ] as [$method, $uri, $body]) {
        $response = $kernel->handle(Request::create($uri, $method, [], [], [], $server, $body));
        $result[] = ['status' => $response->getStatusCode(), 'body' => $response->getContent()];
    }
    // Without \/ here, as dart:convert writes the wrapper around the bodies.
    echo json_encode($result, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES), "\n";
    exit(0);
}

if ($step === 'form') { // [cookies]: the page of a form, or with its cookies the post.
    $app->booted(function () use ($cookie) {
        config(['session.driver' => 'database', 'session.cookie' => $cookie]);
        Route::middleware('web')->group(function () {
            Route::get('/form', function () {
                Cookie::queue('theme', 'dark é', 10);

                return 'form';
            });
            Route::post('/form', fn (Request $request) => ['theme' => $request->cookie('theme')]);
        });
    });
    $cookies = [];
    foreach (array_filter(explode('; ', $argv[2] ?? '')) as $pair) {
        [$name, $value] = explode('=', $pair, 2);
        $cookies[$name] = rawurldecode($value);
    }
    // What a script of the page sends (axios): the cookie as it is.
    $server = ['HTTP_ACCEPT' => 'application/json'] + ($cookies ? ['HTTP_X_XSRF_TOKEN' => $cookies['XSRF-TOKEN']] : []);
    $response = $app->make(Illuminate\Contracts\Http\Kernel::class)
        ->handle(Request::create('/form', $cookies ? 'POST' : 'GET', [], $cookies, [], $server));
    echo json_encode([
        'status' => $response->getStatusCode(),
        'body' => json_decode($response->getContent()) ?? $response->getContent(),
        'cookies' => implode('; ', array_map(fn ($one) => $one->getName().'='.rawurlencode($one->getValue()), $response->headers->getCookies())),
    ], JSON_UNESCAPED_UNICODE), "\n";
    exit(0);
}

if ($step === 'jsonapi') {
    $classes = <<<'PHP'
    class MatrixAuthor extends \Illuminate\Database\Eloquent\Model { protected $table = 'authors'; public $timestamps = false; }
    class MatrixComment extends \Illuminate\Database\Eloquent\Model {
        protected $table = 'comments'; public $timestamps = false;
        public function author() { return $this->belongsTo(MatrixAuthor::class, 'author_id'); }
    }
    class MatrixPost extends \Illuminate\Database\Eloquent\Model {
        protected $table = 'posts'; public $timestamps = false;
        public function author() { return $this->belongsTo(MatrixAuthor::class, 'author_id'); }
        public function comments() { return $this->hasMany(MatrixComment::class, 'post_id'); }
        public function labels() { return $this->belongsToMany(MatrixLabel::class, 'label_post', 'post_id', 'label_id')->withPivot('rank'); }
    }
    class MatrixLabel extends \Illuminate\Database\Eloquent\Model { protected $table = 'labels'; public $timestamps = false; }
    class MatrixNote extends \Illuminate\Database\Eloquent\Model {
        protected $table = 'notes'; public $timestamps = false;
        public function subject() { return $this->morphTo(); }
    }
    class MatrixAuthorResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'authors'; }
        public function toAttributes($request) { return ['name' => $this->resource->name]; }
    }
    class MatrixCommentResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'comments'; }
        public function toAttributes($request) { return ['body' => $this->resource->body, 'stars' => $this->resource->stars]; }
        public function toRelationships($request) { return ['author' => MatrixAuthorResource::class]; }
    }
    class MatrixLabelResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'labels'; }
        public function toAttributes($request) { return ['name' => $this->resource->name]; }
    }
    class MatrixNoteResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'notes'; }
        public function toAttributes($request) { return ['body' => $this->resource->body]; }
        public function toRelationships($request) {
            return ['subject' => fn ($note) => $note->subject instanceof MatrixPost
                ? new MatrixPostResource($note->subject)
                : new MatrixAuthorResource($note->subject)];
        }
    }
    class MatrixPostResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'posts'; }
        public function toAttributes($request) { return ['title' => $this->resource->title, 'body' => $this->resource->body]; }
        public function toRelationships($request) { return ['author' => MatrixAuthorResource::class, 'comments' => MatrixCommentResource::class, 'labels' => MatrixLabelResource::class]; }
        public function toLinks($request) { return ['self' => '/posts/'.$this->resource->id]; }
        public function toMeta($request) { return ['views' => 3]; }
    }
    class MatrixRankedLabelResource extends MatrixLabelResource {
        public function toMeta($request) { return ['rank' => $this->resource->pivot->rank]; }
    }
    class MatrixRankedResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'posts'; }
        public function toAttributes($request) { return []; }
        public function toRelationships($request) { return ['labels' => MatrixRankedLabelResource::class]; }
    }
    // The default toArray: the array of the model.
    class MatrixWholeResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'posts'; }
        public function toRelationships($request) { return ['author' => MatrixAuthorResource::class, 'comments' => MatrixCommentResource::class]; }
    }
    // Closures that give resources, not models.
    class MatrixResolvedResource extends Illuminate\Http\Resources\JsonApi\JsonApiResource {
        public function toType($request) { return 'posts'; }
        public function toAttributes($request) { return ['title' => $this->resource->title]; }
        public function toRelationships($request) {
            return [
                'author' => fn ($post) => new MatrixAuthorResource($post->author),
                'comments' => fn ($post) => MatrixCommentResource::collection($post->comments),
            ];
        }
    }
    PHP;
    eval($classes);
    $author = fn (int $id, string $name) => (new MatrixAuthor)->forceFill(['id' => $id, 'name' => $name]);
    $comment = fn (int $id, string $body, $by) => (new MatrixComment)
        ->forceFill(['id' => $id, 'body' => $body, 'stars' => $id * 2])->setRelation('author', $by);
    $post = function (int $id, $by, array $comments) {
        return (new MatrixPost)->forceFill(['id' => $id, 'title' => "T$id", 'body' => "B$id"])
            ->setRelation('author', $by)
            ->setRelation('comments', new Illuminate\Database\Eloquent\Collection($comments));
    };
    $ana = $author(1, 'Ana');
    $budi = $author(2, 'Budi');
    $one = $post(1, $ana, [$comment(1, 'c1', $budi), $comment(2, 'c2', $ana)]);
    $two = $post(2, $ana, []);
    $three = $post(3, null, []);
    $label = (new MatrixLabel)->forceFill(['id' => 1, 'name' => 'dart']);
    $one->setRelation('labels', new Illuminate\Database\Eloquent\Collection([$label]));
    $two->setRelation('labels', new Illuminate\Database\Eloquent\Collection([$label]));
    $note = fn (int $id, $subject) => (new MatrixNote)->forceFill(['id' => $id, 'body' => "n$id"])->setRelation('subject', $subject);
    $notes = [$note(1, $one), $note(2, $ana), $note(3, $two)];
    $app->booted(function () use ($one, $two, $three, $notes) {
        // Rows, for what is loaded only because the query asks for it.
        foreach (['authors', 'posts', 'comments', 'labels', 'label_post'] as $table) {
            Schema::dropIfExists($table);
        }
        Schema::create('authors', fn ($t) => [$t->id(), $t->string('name')]);
        Schema::create('posts', fn ($t) => [$t->id(), $t->string('title'), $t->string('body'), $t->integer('author_id')]);
        Schema::create('comments', fn ($t) => [$t->id(), $t->string('body'), $t->integer('stars'), $t->integer('post_id'), $t->integer('author_id')]);
        Schema::create('labels', fn ($t) => [$t->id(), $t->string('name')]);
        Schema::create('label_post', fn ($t) => [$t->integer('post_id'), $t->integer('label_id'), $t->integer('rank')]);
        DB::table('authors')->insert([['id' => 1, 'name' => 'Ana'], ['id' => 2, 'name' => 'Budi']]);
        DB::table('posts')->insert(array_map(fn ($id) => ['id' => $id, 'title' => "T$id", 'body' => "B$id", 'author_id' => 1], [1, 2, 3]));
        DB::table('comments')->insert([
            ['id' => 1, 'body' => 'c1', 'stars' => 2, 'post_id' => 1, 'author_id' => 2],
            ['id' => 2, 'body' => 'c2', 'stars' => 4, 'post_id' => 1, 'author_id' => 1],
        ]);
        DB::table('labels')->insert(['id' => 1, 'name' => 'dart']);
        DB::table('label_post')->insert(array_map(fn ($id) => ['post_id' => $id, 'label_id' => 1, 'rank' => $id < 3 ? 1 : 2], [1, 2, 3]));
        Route::get('/jsonapi/ranked', fn () => MatrixRankedResource::collection(MatrixPost::orderBy('id')->get()));
        Route::get('/jsonapi/stored', fn () => new MatrixPostResource(MatrixPost::find(1)));
        Route::get('/jsonapi/whole', fn () => new MatrixWholeResource(MatrixPost::find(1)));
        Route::get('/jsonapi/whole-loaded', fn () => new MatrixWholeResource(MatrixPost::with('author')->find(1)));
        Route::get('/jsonapi/wholes', fn () => MatrixWholeResource::collection(MatrixPost::orderBy('id')->get()));
        Route::get('/jsonapi/resolved', fn () => new MatrixResolvedResource(MatrixPost::find(1)));
        Route::get('/jsonapi/notes', fn () => MatrixNoteResource::collection(collect($notes)));
        Route::get('/jsonapi/configured', function () use ($two) {
            Illuminate\Http\Resources\JsonApi\JsonApiResource::configure(version: '1.1', ext: ['atomic'], meta: ['a' => 1]);

            return new MatrixPostResource($two);
        });
        Route::get('/jsonapi/post', fn () => new MatrixPostResource($one));
        Route::get('/jsonapi/empty', fn () => new MatrixPostResource($two));
        Route::get('/jsonapi/none', fn () => new MatrixPostResource($three));
        Route::get('/jsonapi/posts', fn () => MatrixPostResource::collection(collect([$one, $two])));
        Route::get('/jsonapi/page', fn () => MatrixPostResource::collection(
            new LengthAwarePaginator([$one, $two], 30, 2, 2, ['path' => 'http://localhost/posts'])
        ));
    });
    $kernel = $app->make(Illuminate\Contracts\Http\Kernel::class);
    $result = [];
    foreach ([
        '/jsonapi/post',
        '/jsonapi/post?include=author',
        '/jsonapi/post?include=comments',
        '/jsonapi/post?include=comments.author',
        '/jsonapi/post?include=author,comments.author',
        '/jsonapi/post?fields[posts]=title',
        '/jsonapi/post?fields[posts]=',
        '/jsonapi/post?include=comments&fields[comments]=body',
        '/jsonapi/post?include=nothing',
        '/jsonapi/empty?include=comments',
        '/jsonapi/none?include=author',
        '/jsonapi/posts?include=author',
        '/jsonapi/posts?include=comments.author',
        '/jsonapi/page?include=author',
        '/jsonapi/post?include=labels',
        '/jsonapi/posts?include=labels',
        '/jsonapi/notes?include=subject',
        '/jsonapi/notes?include=subject.author',
        '/jsonapi/notes?include=subject&fields[authors]=name',
        '/jsonapi/ranked?include=labels',
        '/jsonapi/stored?include=author,comments.author,labels',
        '/jsonapi/whole',
        '/jsonapi/whole?include=author,comments',
        '/jsonapi/whole-loaded?include=author,comments',
        '/jsonapi/wholes?include=comments.author',
        '/jsonapi/resolved?include=author,comments',
        '/jsonapi/resolved?include=comments.author',
        '/jsonapi/post?fields[posts][]=title',
        '/jsonapi/post?fields=title',
        '/jsonapi/post?fields[posts]=title,nothing',
        '/jsonapi/post?fields[posts]=0',
        '/jsonapi/post?include=author&fields[authors]=',
        '/jsonapi/post?include[]=author',
        '/jsonapi/post?include=',
        '/jsonapi/post?include=author,author',
        '/jsonapi/post?include=comments,author',
        '/jsonapi/post?include=comments.author.nothing',
        '/jsonapi/configured',
    ] as $uri) {
        $response = $kernel->handle(Request::create($uri, 'GET', [], [], [], ['HTTP_ACCEPT' => 'application/vnd.api+json']));
        // Without \/, and with the keys in the order Laravel wrote them.
        $result[] = [
            'uri' => $uri,
            'status' => $response->getStatusCode(),
            'type' => $response->headers->get('content-type'),
            'body' => json_encode(json_decode($response->getContent()), JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES),
        ];
    }
    echo json_encode($result, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES), "\n";
    exit(0);
}

$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
config([
    'session.driver' => 'database',
    'session.cookie' => $cookie,
    'session.encrypt' => getenv('SESSION_ENCRYPT') === 'true',
    'session.serialization' => getenv('SESSION_SERIALIZATION') ?: 'php',
]);
$session = fn () => app('session')->driver();

switch ($step) {
    case 'migrate':
        // The user of the login key: the session handler loads it.
        Schema::create('users', function ($table) {
            $table->id();
            $table->string('name');
            $table->string('email')->unique();
            $table->string('password');
            $table->rememberToken();
            $table->timestamps();
        });
        DB::table('users')->insert(['id' => 7, 'name' => 'Ana', 'email' => 'ana@example.com', 'password' => Hash::make('secret')]);
        // laravel/laravel's sessions migration.
        Schema::create('sessions', function ($table) {
            $table->string('id')->primary();
            $table->foreignId('user_id')->nullable()->index();
            $table->string('ip_address', 45)->nullable();
            $table->text('user_agent')->nullable();
            $table->longText('payload');
            $table->integer('last_activity')->index();
        });
        // laravel/sanctum's personal_access_tokens migration (4.x).
        Schema::create('personal_access_tokens', function ($table) {
            $table->id();
            $table->morphs('tokenable');
            $table->text('name');
            $table->string('token', 64)->unique();
            $table->text('abilities')->nullable();
            $table->timestamp('last_used_at')->nullable();
            $table->timestamp('expires_at')->nullable()->index();
            $table->timestamps();
        });
        echo app()->version(), ' PHP ', PHP_VERSION, "\n";
        break;

    case 'token-write': // [expired]
        Illuminate\Database\Eloquent\Relations\Relation::morphMap([App\Models\User::class => MatrixTokenUser::class]);
        $new = MatrixTokenUser::find(7)->createToken('matrix', ['posts:read']);
        if (($argv[2] ?? '') === 'expired') {
            $new->accessToken->forceFill(['expires_at' => now()->subMinute()])->save();
        }
        echo json_encode(['plain' => $new->plainTextToken]), "\n";
        break;

    case 'jwt-write': // [expired]
    case 'jwt-read': // <token>
        // Package discovery does not run (--no-scripts): register tymon here.
        $app->register(Tymon\JWTAuth\Providers\LaravelServiceProvider::class);
        config([
            'auth.guards.jwt' => ['driver' => 'jwt', 'provider' => 'users'],
            'auth.providers.users.model' => MatrixJwtUser::class,
            // tymon's blacklist reads the cache; Laravel 11+ defaults to the
            // database store, whose table this test database does not have.
            'cache.default' => 'array',
        ]);
        if ($step === 'jwt-write') {
            $user = MatrixJwtUser::find(7);
            $token = ($argv[2] ?? '') === 'expired'
                ? Tymon\JWTAuth\Facades\JWTAuth::customClaims(['exp' => time() - 60])->fromUser($user)
                : Tymon\JWTAuth\Facades\JWTAuth::fromUser($user);
            echo json_encode(['plain' => $token]), "\n";
        } else {
            // tymon's own guard: required_claims, lock_subject's prv, exp.
            $guard = Auth::guard('jwt');
            $guard->setToken($argv[2]);
            echo json_encode(['user' => $guard->user()?->id]), "\n";
        }
        break;

    case 'token-read': // <plain token>
        Illuminate\Database\Eloquent\Relations\Relation::morphMap([App\Models\User::class => MatrixTokenUser::class]);
        // Sanctum's own guard, as `auth:sanctum` runs it for a bearer token.
        $guard = new Laravel\Sanctum\Guard(app('auth'), null, null);
        $user = $guard(Request::create('/', 'GET', [], [], [], ['HTTP_AUTHORIZATION' => 'Bearer '.$argv[2]]));
        $id = (int) explode('|', $argv[2])[0];
        echo json_encode([
            'user' => $user?->id,
            'can' => $user ? $user->tokenCan('posts:read') : null,
            'cannot' => $user ? $user->tokenCan('posts:write') : null,
            'last_used' => DB::table('personal_access_tokens')->where('id', $id)->value('last_used_at') !== null,
        ]), "\n";
        break;

    case 'write':
        $store = $session();
        $store->start();
        $store->put('name', 'Ana é');
        $store->put($login, 7);
        $store->flash('status', 'saved');
        $store->save();
        echo json_encode([
            'id' => $store->getId(),
            'cookie' => app('encrypter')->encrypt(
                CookieValuePrefix::create($cookie, app('encrypter')->getKey()).$store->getId(),
                false,
            ),
        ]), "\n";
        break;

    case 'read':
        $store = $session();
        $store->setId($argv[2]);
        $store->start();
        $guard = Auth::guard('web');
        $user = $guard->user();
        echo json_encode([
            'name' => $store->get('name'),
            'login' => $store->get($login),
            'daravel' => $store->get('daravel'),
            'status' => $store->get('status'),
            'token' => strlen((string) $store->token()),
            'user' => $user?->id,
            // AuthenticateSession's check, on the versions that have it.
            'password_hash' => $user && method_exists($guard, 'hashPasswordForCookie')
                ? hash_equals($guard->hashPasswordForCookie($user->password), (string) $store->get('password_hash_web'))
                : null,
        ], JSON_UNESCAPED_UNICODE), "\n";
        break;

    case 'errors-write':
        $store = $session();
        $store->start();
        $store->flash('errors', (new Illuminate\Support\ViewErrorBag)->put(
            'default',
            new Illuminate\Support\MessageBag(['title' => ['Laravel says.']]),
        ));
        $store->save();
        echo json_encode([
            'id' => $store->getId(),
            'cookie' => app('encrypter')->encrypt(
                CookieValuePrefix::create($cookie, app('encrypter')->getKey()).$store->getId(),
                false,
            ),
        ]), "\n";
        break;

    case 'errors-read':
        $store = $session();
        $store->setId($argv[2]);
        $store->start();
        $errors = $store->get('errors');
        // What ShareErrorsFromSession and Inertia call.
        echo json_encode([
            'bag' => $errors instanceof Illuminate\Support\ViewErrorBag,
            'any' => $errors->any(),
            'first' => $errors->getBag('default')->first('title'),
            'bags' => array_keys($errors->getBags()),
        ]), "\n";
        break;

    case 'remember-write':
        $session()->start();
        $guard = Auth::guard('web');
        $guard->login(App\Models\User::find(7), true);
        $name = $guard->getRecallerName();
        foreach (Cookie::getQueuedCookies() as $queued) {
            if ($queued->getName() === $name) {
                echo json_encode(['name' => $name, 'cookie' => app('encrypter')->encrypt(
                    CookieValuePrefix::create($name, app('encrypter')->getKey()).$queued->getValue(),
                    false,
                )]), "\n";
            }
        }
        break;

    case 'recall':
        $session()->start();
        $clear = CookieValuePrefix::remove(app('encrypter')->decrypt($argv[3], false));
        $guard = Auth::guard('web');
        $guard->setRequest(Request::create('/', 'GET', [], [$argv[2] => $clear]));
        echo json_encode(['user' => $guard->user()?->id]), "\n";
        break;

    case 'format':
        $payload = base64_decode(DB::table('sessions')->where('id', $argv[2])->value('payload'));
        echo $payload[0] === '{' ? 'json' : ($payload[1] === ':' ? 'php' : 'encrypted'), "\n";
        break;

    case 'crypt':
        echo json_encode([
            'encrypt' => Crypt::encrypt('fröm laravel'),
            'string' => Crypt::encryptString('fröm laravel'),
            'hash' => Hash::make('secret'),
        ]), "\n";
        break;

    case 'decrypt':
        echo json_encode([
            'encrypt' => Crypt::decrypt($argv[2]),
            'string' => Crypt::decryptString($argv[3]),
            'hash' => Hash::check('secret', $argv[4]),
        ], JSON_UNESCAPED_UNICODE), "\n";
        break;

    default:
        throw new InvalidArgumentException($step);
}
