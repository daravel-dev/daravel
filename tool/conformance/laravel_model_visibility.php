<?php

// Writes the golden for what a model's array holds under `$hidden`,
// `$visible`, `makeVisible` and `makeHidden`: for every combination below,
// the keys of `toArray()` of an Eloquent model, in order.
//
//   php laravel_model_visibility.php <path to vendor/autoload.php> > laravel_model_visibility.json
//
// The model has the attributes id, name, email and password, the appended
// accessor `label` and the loaded relations `posts` and `blogPosts` (written
// as `blog_posts`, and hidden or shown by the name it was loaded under); no
// database is used.
// A row is [hidden, visible, calls, keys], a call being [method, names].

use Illuminate\Database\Eloquent\Collection;
use Illuminate\Database\Eloquent\Model;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_model_visibility.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

class VisibilityProbe extends Model
{
    public $timestamps = false;

    protected $guarded = [];

    protected $appends = ['label'];

    public function getLabelAttribute(): string
    {
        return 'label of '.$this->attributes['name'];
    }
}

$hiddens = [[], ['password'], ['password', 'email'], ['label'], ['posts'], ['blogPosts']];
$visibles = [[], ['id'], ['id', 'name'], ['id', 'name', 'password'], ['id', 'label', 'posts'], ['id', 'blogPosts']];
$calls = [
    [],
    [['makeVisible', ['password']]],
    [['makeVisible', ['email']]],
    [['makeVisible', ['password', 'email']]],
    [['makeVisible', ['label']]],
    [['makeVisible', ['posts']]],
    [['makeVisible', ['nope']]],
    [['makeVisible', []]],
    [['makeHidden', ['name']]],
    [['makeHidden', ['label']]],
    [['makeHidden', ['posts']]],
    [['makeHidden', []]],
    [['makeHidden', ['name']], ['makeVisible', ['name']]],
    [['makeVisible', ['name']], ['makeHidden', ['name']]],
    [['makeVisible', ['password']], ['makeHidden', ['password']]],
    [['makeHidden', ['password']], ['makeVisible', ['password']]],
    [['makeVisible', ['password']], ['makeVisible', ['email']]],
    [['makeHidden', ['id']], ['makeHidden', ['name']]],
    [['makeVisible', ['password']], ['makeHidden', ['name']], ['makeVisible', ['name']]],
    [['makeHidden', ['id']], ['makeVisible', ['name']]],
    [['makeHidden', ['name']], ['makeVisible', ['password']]],
    [['makeHidden', ['name', 'id']], ['makeVisible', ['name']]],
    [['makeVisible', ['blogPosts']]],
    [['makeVisible', ['blog_posts']]],
    [['makeHidden', ['blogPosts']]],
    [['makeHidden', ['blog_posts']]],
];

$rows = [];
foreach ($hiddens as $hidden) {
    foreach ($visibles as $visible) {
        foreach ($calls as $sequence) {
            $model = new VisibilityProbe();
            $model->setRawAttributes(['id' => 1, 'name' => 'Ann', 'email' => 'ann@example.com', 'password' => 'secret']);
            $model->setRelation('posts', new Collection());
            $model->setRelation('blogPosts', new Collection());
            $model->setHidden($hidden);
            $model->setVisible($visible);
            foreach ($sequence as [$method, $names]) {
                $model->{$method}($names);
            }
            $rows[] = [$hidden, $visible, $sequence, array_keys($model->toArray())];
        }
    }
}

echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo "  \"rows\": [\n";
foreach ($rows as $i => $row) {
    echo '    '.json_encode($row).($i + 1 < count($rows) ? ',' : '')."\n";
}
echo "  ]\n}\n";
