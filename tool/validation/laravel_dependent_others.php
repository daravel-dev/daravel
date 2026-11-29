<?php

// Writes the golden for the rules that depend on another field's value
// through `parseDependentRuleParameters` and a loose `in_array`, other than
// required_if and required_unless (those have laravel_required_if.json):
// accepted_if, declined_if, prohibited_if, prohibited_unless, missing_if,
// missing_unless, present_if, present_unless, exclude_if, exclude_unless.
//
//   php laravel_dependent_others.php <path to vendor/autoload.php> > laravel_dependent_others.json
//
// Each row is [rule, parameters, data, other has `boolean`, errors,
// validated keys or null when validation failed], run through
// Validator::make of the installed Laravel with its own English messages.

use Illuminate\Container\Container;
use Illuminate\Translation\ArrayLoader;
use Illuminate\Translation\Translator;
use Illuminate\Validation\Factory;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_dependent_others.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

$lang = dirname($autoload).'/laravel/framework/src/Illuminate/Translation/lang/en/validation.php';
$loader = new ArrayLoader();
$loader->addMessages('en', 'validation', require $lang);
$factory = new Factory(new Translator($loader, 'en'), new Container());

// The field under test, in the state where the rule's outcome shows
// whether the other field matched.
$subjects = [
    'accepted_if' => ['x' => 'no'],
    'declined_if' => ['x' => 'yes'],
    'prohibited_if' => ['x' => 'v'],
    'prohibited_unless' => ['x' => 'v'],
    'missing_if' => ['x' => 'v'],
    'missing_unless' => ['x' => 'v'],
    'present_if' => [],
    'present_unless' => [],
    'exclude_if' => ['x' => 'v'],
    'exclude_unless' => ['x' => 'v'],
];

$absent = new stdClass();
$others = [
    $absent, null, true, false, 1, 0, 1.0, 0.0, 100000000000005.0, 10,
    '1', '1.0', '01', '1e1', ' 1', '1 ', '0', 'abc', 'ABC', '',
    'true', 'false', 'null', [], ['1'],
];
$parameters = ['1', '1.0', '100000000000005', '10', '0', 'true', 'false', 'null', 'abc', 'a,1', ''];

$booleanOthers = [$absent, null, true, false, 1, 0, 1.0, '1', '0', 'true', 'false', 'on', 'yes', 'abc', ''];
$booleanParameters = ['true', 'false', '1', '0'];

$rows = [];
$run = function (string $rule, string $parameter, $other, bool $boolean) use ($factory, $subjects, $absent, &$rows) {
    $data = $subjects[$rule];
    if ($other !== $absent) {
        $data['b'] = $other;
    }
    $tail = str_starts_with($rule, 'exclude_') ? '|string' : '';
    $rules = ['x' => "$rule:b,$parameter$tail"];
    if ($boolean) {
        $rules['b'] = 'boolean';
    }
    $validator = $factory->make($data, $rules);
    $errors = $validator->errors()->toArray();
    $validated = $errors === [] ? array_keys($validator->validated()) : null;
    $rows[] = [$rule, $parameter, (object) $data, $boolean, (object) $errors, $validated];
};

foreach (array_keys($subjects) as $rule) {
    foreach ($others as $other) {
        foreach ($parameters as $parameter) {
            $run($rule, $parameter, $other, false);
        }
    }
    foreach ($booleanOthers as $other) {
        foreach ($booleanParameters as $parameter) {
            $run($rule, $parameter, $other, true);
        }
    }
}

$flags = JSON_PRESERVE_ZERO_FRACTION | JSON_UNESCAPED_SLASHES;
echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo "  \"rows\": [\n";
foreach ($rows as $i => $row) {
    echo '    '.json_encode($row, $flags).($i + 1 < count($rows) ? ',' : '')."\n";
}
echo "  ]\n}\n";
