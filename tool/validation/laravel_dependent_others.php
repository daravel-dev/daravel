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
$runWith = function (string $rule, string $parameter, array $data, bool $boolean) use ($factory, &$rows) {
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
$run = function (string $rule, string $parameter, $other, bool $boolean) use ($runWith, $subjects, $absent) {
    $data = $subjects[$rule];
    if ($other !== $absent) {
        $data['b'] = $other;
    }
    $runWith($rule, $parameter, $data, $boolean);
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

// Single rows for what the grid does not reach: integers beyond 64 bits
// (PHP compares two such strings as text when their doubles are equal),
// integers above 2^53, lists and maps under a `boolean` rule, upper case
// spellings of true, false and null, and the shapes PHP does and does not
// take for a number.
foreach ([
    ['accepted_if', '99999999999999999998', ['x' => 'no', 'b' => '99999999999999999999'], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => '99999999999999999999'], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => '100000000000000000000'], false],
    ['accepted_if', '1e20', ['x' => 'no', 'b' => '99999999999999999999'], false],
    ['accepted_if', '1e20', ['x' => 'no', 'b' => '100000000000000000000'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => '9223372036854775807'], false],
    ['accepted_if', '9223372036854775807', ['x' => 'no', 'b' => '9223372036854775808'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => '9223372036854775809'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => '9223372036854775808'], false],
    ['accepted_if', '-9223372036854775810', ['x' => 'no', 'b' => '-9223372036854775809'], false],
    ['accepted_if', '-9223372036854775809', ['x' => 'no', 'b' => '-9223372036854775809'], false],
    ['accepted_if', '9223372036854775808.0', ['x' => 'no', 'b' => '9223372036854775809'], false],
    ['accepted_if', '2e999', ['x' => 'no', 'b' => '1e999'], false],
    ['accepted_if', '1e999', ['x' => 'no', 'b' => '1e999'], false],
    ['accepted_if', '-1e999', ['x' => 'no', 'b' => '1e999'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => 9223372036854775807], false],
    ['accepted_if', '9223372036854775807', ['x' => 'no', 'b' => 9223372036854775807], false],
    ['accepted_if', '9223372036854775806', ['x' => 'no', 'b' => 9223372036854775807], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => 1.0E+20], false],
    ['prohibited_unless', '12345678901234567890', ['x' => 'v', 'b' => '12345678901234567891'], false],
    ['prohibited_unless', '12345678901234567890', ['x' => 'v', 'b' => '12345678901234567890'], false],
    ['exclude_unless', '12345678901234567890', ['x' => 'v', 'b' => '12345678901234567891'], false],
    ['exclude_if', '12345678901234567890', ['x' => 'v', 'b' => '12345678901234567891'], false],
    ['accepted_if', '9007199254740992', ['x' => 'no', 'b' => 9007199254740993], false],
    ['accepted_if', '9007199254740993', ['x' => 'no', 'b' => 9007199254740993], false],
    ['accepted_if', '9007199254740992.0', ['x' => 'no', 'b' => 9007199254740993], false],
    ['accepted_if', '9007199254740992', ['x' => 'no', 'b' => '9007199254740993'], false],
    ['accepted_if', '9007199254740992.0', ['x' => 'no', 'b' => '9007199254740993'], false],
    ['accepted_if', 'true', ['x' => 'no', 'b' => ['1']], true],
    ['accepted_if', 'false', ['x' => 'no', 'b' => ['1']], true],
    ['accepted_if', 'false', ['x' => 'no', 'b' => []], true],
    ['accepted_if', 'true', ['x' => 'no', 'b' => []], true],
    ['accepted_if', 'true', ['x' => 'no', 'b' => ['k' => 1]], true],
    ['accepted_if', '1', ['x' => 'no', 'b' => ['1']], false],
    ['accepted_if', 'true', ['x' => 'no', 'b' => 'TRUE'], false],
    ['accepted_if', 'TRUE', ['x' => 'no', 'b' => 'true'], false],
    ['accepted_if', 'TRUE', ['x' => 'no', 'b' => true], false],
    ['accepted_if', 'true', ['x' => 'no', 'b' => 'TRUE'], true],
    ['accepted_if', 'false', ['x' => 'no', 'b' => 'FALSE'], true],
    ['accepted_if', 'true', ['x' => 'no', 'b' => 'FALSE'], true],
    ['accepted_if', 'NULL', ['x' => 'no', 'b' => null], false],
    ['accepted_if', 'Null', ['x' => 'no'], false],
    ['accepted_if', 'NULL', ['x' => 'no', 'b' => 'NULL'], false],
    ['accepted_if', 'null', ['x' => 'no', 'b' => 'NULL'], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => '+1'], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => '1.'], false],
    ['accepted_if', '0.5', ['x' => 'no', 'b' => '.5'], false],
    ['accepted_if', '26', ['x' => 'no', 'b' => '0x1A'], false],
    ['accepted_if', '1000', ['x' => 'no', 'b' => '1_000'], false],
    ['accepted_if', '1000', ['x' => 'no', 'b' => '1E3'], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => "\t1\n"], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => '1e'], false],
    ['accepted_if', '0', ['x' => 'no', 'b' => '-0'], false],
    ['accepted_if', '0', ['x' => 'no', 'b' => -0.0], false],
    ['accepted_if', 'false', ['x' => 'no', 'b' => 0.0], true],
    ['accepted_if', 'abc', ['x' => 'no', 'b' => 0], false],
    ['accepted_if', '1abc', ['x' => 'no', 'b' => 1], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => '1abc'], false],
    // Twenty or more integer digits with a fraction or an exponent.
    ['accepted_if', '10000000000000000000', ['x' => 'no', 'b' => '10000000000000000000.0'], false],
    ['accepted_if', '10000000000000000000.0', ['x' => 'no', 'b' => '10000000000000000000'], false],
    ['accepted_if', '10000000000000000000.00', ['x' => 'no', 'b' => '10000000000000000000.0'], false],
    ['accepted_if', '10000000000000000000.0', ['x' => 'no', 'b' => '10000000000000000000.0'], false],
    ['accepted_if', '123456789012345678901.6', ['x' => 'no', 'b' => '123456789012345678901.5'], false],
    ['accepted_if', '100000000000000000000', ['x' => 'no', 'b' => '100000000000000000000e0'], false],
    ['accepted_if', '1e19', ['x' => 'no', 'b' => '10000000000000000000.0'], false],
    ['accepted_if', '9999999999999999999.5', ['x' => 'no', 'b' => '10000000000000000000.5'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => '9223372036854775808.0'], false],
    ['accepted_if', '1000000000000000000', ['x' => 'no', 'b' => '1000000000000000000.0'], false],
    ['accepted_if', '1e20', ['x' => 'no', 'b' => '100000000000000000000.0'], false],
    ['accepted_if', '100000000000000000000.0', ['x' => 'no', 'b' => '1e20'], false],
    // The text comparison is of the strings as sent.
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => ' 99999999999999999999'], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => "99999999999999999999\n"], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => '+99999999999999999999'], false],
    ['accepted_if', '99999999999999999999', ['x' => 'no', 'b' => '099999999999999999999'], false],
    ['accepted_if', '9223372036854775808', ['x' => 'no', 'b' => '00009223372036854775808'], false],
    ['accepted_if', '9223372036854775807', ['x' => 'no', 'b' => '00009223372036854775807'], false],
    ['accepted_if', '1', ['x' => 'no', 'b' => '0000000000000000000000001'], false],
    // The smallest integer.
    ['accepted_if', '-9223372036854775808', ['x' => 'no', 'b' => '-9223372036854775808'], false],
    ['accepted_if', '-9223372036854775808', ['x' => 'no', 'b' => '-9223372036854775808 '], false],
    ['accepted_if', '-9223372036854775808', ['x' => 'no', 'b' => ' -9223372036854775808'], false],
    ['accepted_if', '-9223372036854775809', ['x' => 'no', 'b' => '-9223372036854775808'], false],
    ['accepted_if', '-9223372036854775808.0', ['x' => 'no', 'b' => '-9223372036854775808'], false],
    ['accepted_if', '9223372036854775807', ['x' => 'no', 'b' => '9223372036854775807 '], false],
    // Infinities written differently.
    ['accepted_if', str_repeat('9', 400), ['x' => 'no', 'b' => '1e999'], false],
    ['accepted_if', str_repeat('9', 399).'8', ['x' => 'no', 'b' => str_repeat('9', 400)], false],
    // A number against an integer beyond 64 bits.
    ['accepted_if', '-9223372036854775809', ['x' => 'no', 'b' => PHP_INT_MIN], false],
    ['accepted_if', '9223372036854775807', ['x' => 'no', 'b' => 9.2233720368547758E+18], false],
    ['accepted_if', '100000000000000000001', ['x' => 'no', 'b' => 1.0E+20], false],
] as [$rule, $parameter, $data, $boolean]) {
    $runWith($rule, $parameter, $data, $boolean);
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
