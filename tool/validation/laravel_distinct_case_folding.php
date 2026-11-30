<?php

// Writes the golden for `distinct:ignore_case` and case folding: for every
// entry of Unicode's CaseFolding.txt, whether Laravel reports the code
// point and its folding as duplicates, and the same for a list of named
// pairs (trailing newlines, the Turkish i), for seeded lists of two to six
// strings, and for rows with values that are not strings.
//
//   php laravel_distinct_case_folding.php <vendor/autoload.php> <CaseFolding.txt> > laravel_distinct_case_folding.json
//
// A fold row is [status, code point, [folded code points], indexes with an
// error]; a named row is [label, items, indexes with an error]; a list row
// is [items, indexes with an error]. Items of these three are written as
// lists of code points. A mixed row is [label, items, indexes with an error
// under distinct:ignore_case, the same under distinct:strict,ignore_case],
// its items as JSON values. The file is ASCII.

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

// Items that are not strings, other line ends, folding inside longer
// strings, and pairs that only a later Unicode version folds: each row is
// [label, items, indexes with an error under distinct:ignore_case, the same
// under distinct:strict,ignore_case]. The items are written as JSON values.
$BS = chr(92);
$mixed = [];
foreach ([
    'string 1, int 1' => ['1', 1],
    'string 1, float 1.0' => ['1', 1.0],
    'string 1, true' => ['1', true],
    'string 1, null' => ['1', null],
    'string 0, false' => ['0', false],
    'string -0, float -0.0' => ['-0', -0.0],
    'string 0, float -0.0' => ['0', -0.0],
    'int 1, string 1 LF' => [1, "1\n"],
    'int 1, string space 1' => [1, ' 1'],
    'int 1, string 1.0' => [1, '1.0'],
    'true, string a' => [true, 'a'],
    'true, string 1 LF' => [true, "1\n"],
    'null, empty string, false' => [null, '', false],
    'string 1, int 1, string 1 LF' => ['1', 1, "1\n"],
    'int 1, 1 LF, 1 LF LF' => [1, "1\n", "1\n\n"],
    'string 1.0e+25, float 1e25' => ['1.0e+25', 1e25],
    'string 0.3, float 0.1 + 0.2' => ['0.3', 0.1 + 0.2],
    'float 0.1 + 0.2, string 0.3 LF' => [0.1 + 0.2, "0.3\n"],
    'string of digits, float 1e14' => ['100000000000000', 1e14],
    'string 1.0e-5, float 1e-5' => ['1.0e-5', 1e-5],
    'float 1.5, string 1.5 LF' => [1.5, "1.5\n"],
    'a, a LF, a LF LF' => ['a', "a\n", "a\n\n"],
    'a LF three times' => ["a\n", "a\n", "a\n"],
    'a, A, a, a LF' => ['a', 'A', 'a', "a\n"],
    'a CR, a CR LF' => ["a\r", "a\r\n"],
    'a, a NEL' => ['a', "a\u{85}"],
    'a, a line separator' => ['a', "a\u{2028}"],
    'a, a paragraph separator' => ['a', "a\u{2029}"],
    'a, a VT' => ['a', "a\v"],
    'a, a FF' => ['a', "a\f"],
    'a, a NUL' => ['a', "a\0"],
    'a NUL, A NUL LF' => ["a\0", "A\0\n"],
    'a hash, A hash LF' => ['a#', "A#\n"],
    'a dot star, A dot star LF' => ['a.*', "A.*\n"],
    'a slash, A slash LF' => ['a/', "A/\n"],
    'a backslash, A backslash LF' => ['a'.$BS, 'A'.$BS."\n"],
    'space, space LF' => [' ', " \n"],
    'tab CR twice' => ["\t\r", "\t\r"],
    'deseret inside a word' => ["x\u{10400}y", "X\u{10428}Y"],
    'two adlam letters' => ["\u{1E900}\u{1E921}", "\u{1E922}\u{1E943}"],
    'osage after ascii, LF' => ["a\u{104B0}", "A\u{104D8}\n"],
    'a cherokee word' => ["\u{13A0}\u{AB71}\u{13F8}", "\u{AB70}\u{13A1}\u{13F0}"],
    'K, k, kelvin' => ['K', 'k', "\u{212A}"],
    'final sigma, capital sigma LF' => ["\u{3C2}", "\u{3A3}\n"],
    'the four iotas' => ["\u{345}", "\u{3B9}", "\u{1FBE}", "\u{399}"],
    'capital sharp s, sharp s LF' => ["\u{1E9E}", "\u{DF}\n"],
    'two emoji' => ["\u{1F600}", "\u{1F601}"],
    'two CJK ideographs' => ["\u{4E00}", "\u{4E8C}"],
    'hyphen, underscore' => ['-', '_'],
    'U+1FD3, U+0390 (folded from Unicode 15.1)' => ["\u{1FD3}", "\u{390}"],
    'U+1FE3, U+03B0 (folded from Unicode 15.1)' => ["\u{1FE3}", "\u{3B0}"],
    'U+FB05, U+FB06 (folded from Unicode 15.1)' => ["\u{FB05}", "\u{FB06}"],
    'U+1C89, U+1C8A (Unicode 16)' => ["\u{1C89}", "\u{1C8A}"],
    'U+A7CB, U+0264 (Unicode 16)' => ["\u{A7CB}", "\u{264}"],
    'U+10D50, U+10D70 (Unicode 16)' => ["\u{10D50}", "\u{10D70}"],
] as $label => $items) {
    $errors = function (string $rule) use ($factory, $items): array {
        $validator = $factory->make(['items' => $items], ['items.*' => $rule]);

        return array_map(fn ($key) => (int) substr($key, 6), array_keys($validator->errors()->toArray()));
    };
    $mixed[] = [$label, $items, $errors('distinct:ignore_case'), $errors('distinct:strict,ignore_case')];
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
echo "  ],\n  \"mixed\": [\n";
foreach ($mixed as $i => $row) {
    echo '    '.json_encode($row, JSON_PRESERVE_ZERO_FRACTION).($i + 1 < count($mixed) ? ',' : '')."\n";
}
echo "  ]\n}\n";
