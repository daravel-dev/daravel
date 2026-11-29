<?php

// Writes the golden for `distinct:ignore_case` and case folding: for every
// entry of Unicode's CaseFolding.txt, whether Laravel reports the code
// point and its folding as duplicates, and the same for a list of named
// pairs (trailing newlines, the Turkish i).
//
//   php laravel_distinct_case_folding.php <vendor/autoload.php> <CaseFolding.txt> > laravel_distinct_case_folding.json
//
// A fold row is [status, code point, [folded code points], indexes with an
// error]; a named row is [label, items, indexes with an error]; a list row
// is [items, indexes with an error]. Items are written as lists of code
// points, so the file is ASCII.

use Illuminate\Container\Container;
use Illuminate\Translation\ArrayLoader;
use Illuminate\Translation\Translator;
use Illuminate\Validation\Factory;

if (! isset($argv[2]) || ! is_file($argv[1]) || ! is_file($argv[2])) {
    fwrite(STDERR, "usage: php laravel_distinct_case_folding.php <vendor/autoload.php> <CaseFolding.txt>\n");
    exit(2);
}
require $argv[1];

$factory = new Factory(new Translator(new ArrayLoader(), 'en'), new Container());
$duplicates = function (array $items) use ($factory): array {
    $validator = $factory->make(['items' => $items], ['items.*' => 'distinct:ignore_case']);

    return array_map(fn ($key) => (int) substr($key, 6), array_keys($validator->errors()->toArray()));
};
$text = fn (array $points) => implode('', array_map(fn ($point) => mb_chr($point, 'UTF-8'), $points));
$points = fn (string $value) => array_map('mb_ord', mb_str_split($value, 1, 'UTF-8'));

$folds = [];
foreach (file($argv[2], FILE_IGNORE_NEW_LINES) as $line) {
    if ($line === '' || $line[0] === '#') {
        continue;
    }
    [$code, $status, $mapping] = array_map('trim', explode(';', $line));
    $point = hexdec($code);
    $folded = array_map('hexdec', explode(' ', $mapping));
    $folds[] = [$status, $point, $folded, $duplicates([$text([$point]), $text($folded)])];
}

$named = [];
foreach ([
    'a, a LF' => ['a', "a\n"],
    'a LF, a' => ["a\n", 'a'],
    'A, a LF' => ['A', "a\n"],
    'a LF, a LF LF' => ["a\n", "a\n\n"],
    'a, a LF LF' => ['a', "a\n\n"],
    'a, a CR LF' => ['a', "a\r\n"],
    'a, a CR' => ['a', "a\r"],
    'a, a space' => ['a', 'a '],
    'a, LF a' => ['a', "\na"],
    'empty, LF' => ['', "\n"],
    'a LF, A LF' => ["a\n", "A\n"],
    'a, b, A LF' => ['a', 'b', "A\n"],
    'dotless i, I' => ["\u{131}", 'I'],
    'dotless i, i' => ["\u{131}", 'i'],
    'I with dot, i' => ["\u{130}", 'i'],
    'I with dot, I' => ["\u{130}", 'I'],
    'I with dot, i combining dot' => ["\u{130}", "i\u{307}"],
    'I, i' => ['I', 'i'],
    'long s, s' => ["\u{17F}", 's'],
    'long s, S' => ["\u{17F}", 'S'],
    'kelvin, k' => ["\u{212A}", 'k'],
    'kelvin, K' => ["\u{212A}", 'K'],
    'angstrom, a ring' => ["\u{212B}", "\u{E5}"],
    'ohm, omega' => ["\u{2126}", "\u{3C9}"],
    'sharp s, ss' => ["\u{DF}", 'ss'],
    'sharp s, SS' => ["\u{DF}", 'SS'],
    'sharp s, capital sharp s' => ["\u{DF}", "\u{1E9E}"],
    'final sigma, sigma' => ["\u{3C2}", "\u{3C3}"],
    'final sigma, capital sigma' => ["\u{3C2}", "\u{3A3}"],
    'mu, micro sign' => ["\u{3BC}", "\u{B5}"],
    'Strasse, STRASSE' => ["stra\u{DF}e", 'STRASSE'],
    'word with three foldings' => ["\u{3A3}\u{3C2}\u{3C3}", "\u{3C3}\u{3C3}\u{3C3}"],
] as $label => $items) {
    $named[] = [$label, array_map($points, $items), $duplicates($items)];
}

// Lists of two to six strings drawn from texts that fold to each other or
// differ by a last line feed. Laravel compares an item with a few
// candidates of its group, not with every other item; these rows show
// what that reports for more than two items.
$pool = [
    'a', 'A', "a\n", "A\n", "a\n\n", 'b', "b\n", 's', 'S', "\u{17F}", "s\n", "\u{17F}\n",
    'i', 'I', "\u{130}", "\u{131}", "\u{13A0}", "\u{AB70}", "\u{DF}", "\u{1E9E}", 'ss',
    '1', "1\n", '', "\n", 'ab', "AB\n", 'aB',
];
mt_srand(13441);
$lists = [];
for ($i = 0; $i < 600; $i++) {
    $items = [];
    for ($n = mt_rand(2, 6); $n > 0; $n--) {
        $items[] = $pool[mt_rand(0, count($pool) - 1)];
    }
    $lists[] = [array_map($points, $items), $duplicates($items)];
}

echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo '  "pcre": '.json_encode(PCRE_VERSION).",\n";
echo "  \"folds\": [\n";
foreach ($folds as $i => $row) {
    echo '    '.json_encode($row).($i + 1 < count($folds) ? ',' : '')."\n";
}
echo "  ],\n  \"named\": [\n";
foreach ($named as $i => $row) {
    echo '    '.json_encode($row).($i + 1 < count($named) ? ',' : '')."\n";
}
echo "  ],\n  \"lists\": [\n";
foreach ($lists as $i => $row) {
    echo '    '.json_encode($row).($i + 1 < count($lists) ? ',' : '')."\n";
}
echo "  ]\n}\n";
