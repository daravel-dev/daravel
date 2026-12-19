<?php

// Writes the golden for the name a validation message shows for a field
// (`getDisplayableAttribute`): the custom attributes of the validator, the
// `validation.attributes` translation lines, and the name Laravel makes
// from the field itself, in `:attribute` and in the `:other`, `:values`
// and `:date` of the rules that name another field.
//
//   php laravel_attribute_names.php <path to vendor/autoload.php> > laravel_attribute_names.json
//
// Each row is [data, rules, custom attributes, translation attributes by
// locale, locale, errors], run through Validator::make of the installed
// Laravel with its own English messages; the translator falls back to
// `en`. The translation attributes are the `attributes` array of
// `lang/<locale>/validation.php`, as written there (nested or with dotted
// keys). A locale without an entry has no such array; `{}` is an empty
// one.
//
// A case below is the row without its errors, as JSON: the inputs are
// printed as they are written here, so the file can be compared with this
// list line by line. No case holds a quote or a backslash.

use Illuminate\Container\Container;
use Illuminate\Translation\ArrayLoader;
use Illuminate\Translation\Translator;
use Illuminate\Validation\Factory;

$autoload = $argv[1] ?? null;
if ($autoload === null || ! is_file($autoload)) {
    fwrite(STDERR, "usage: php laravel_attribute_names.php <vendor/autoload.php>\n");
    exit(2);
}
require $autoload;

$lang = dirname($autoload).'/laravel/framework/src/Illuminate/Translation/lang/en/validation.php';
$english = require $lang;

$cases = [
    // A plain field: nothing, a custom attribute, a line, both.
    '[{},{"title":"required"},{},{},"en"]',
    '[{},{"title":"required"},{"title":"headline"},{},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":"heading"}},"en"]',
    '[{},{"title":"required"},{"title":"headline"},{"en":{"title":"heading"}},"en"]',
    '[{},{"title":"required"},{"title":"Headline Text"},{},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":"Heading Text"}},"en"]',
    // A name or a line of another field only.
    '[{},{"title":"required"},{"name":"full name"},{},"en"]',
    '[{},{"title":"required"},{},{"en":{"name":"full name"}},"en"]',
    // A name PHP reads as false: the empty string, "0".
    '[{},{"title":"required"},{"title":""},{},"en"]',
    '[{},{"title":"required"},{"title":"0"},{},"en"]',
    '[{},{"title":"required"},{"title":""},{"en":{"title":"heading"}},"en"]',
    '[{},{"title":"required"},{"title":"0"},{"en":{"title":"heading"}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":""}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":"0"}},"en"]',
    // A line that is not a string: a map, a list, a number.
    '[{},{"title":"required"},{},{"en":{"title":{"a":"b"}}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":["a","b"]}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":5}},"en"]',

    // The name made from the field: underscores, upper case, other signs.
    '[{},{"first_name":"required"},{},{},"en"]',
    '[{},{"firstName":"required"},{},{},"en"]',
    '[{},{"Title":"required"},{},{},"en"]',
    '[{},{"HTTPCode":"required"},{},{},"en"]',
    '[{},{"user_ID":"required"},{},{},"en"]',
    '[{},{"first-name":"required"},{},{},"en"]',
    '[{},{"first name":"required"},{},{},"en"]',
    '[{},{"address2":"required"},{},{},"en"]',
    '[{},{"first_name":"required"},{"first_name":"given name"},{},"en"]',
    '[{},{"first_name":"required"},{},{"en":{"first_name":"given name"}},"en"]',
    '[{},{"firstName":"required"},{},{"en":{"firstName":"given name"}},"en"]',
    '[{},{"firstName":"required"},{},{"en":{"first_name":"given name"}},"en"]',
    '[{},{"firstName":"required"},{"firstName":"given name"},{},"en"]',

    // A nested field: lines as a nested array and under a dotted key.
    '[{"user":{"id":1}},{"user.name":"required"},{},{},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{"user.name":"member name"},{},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"user":{"name":"user name"}}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"user.name":"user name"}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{"user.name":"member name"},{"en":{"user":{"name":"user name"}}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"user":{"name":"nested"},"user.name":"dotted"}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"user.name":"dotted","user":{"name":"nested"}}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"user":"member"}},"en"]',
    '[{"user":{"id":1}},{"user.name":"required"},{},{"en":{"name":"plain name"}},"en"]',
    '[{"user":{"id":1}},{"user.first_name":"required"},{},{},"en"]',
    '[{"user":{"id":1}},{"user.firstName":"required"},{},{},"en"]',

    // A wildcard rule: nothing, then a custom attribute or a line under
    // the rule key, under the key of one item, under both.
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.0.name":"first item name"},{},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.*.name":"item name","items.0.name":"first item name"},{},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.0.name":"first item name","items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items.*.name":"item name"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items":{"*":{"name":"item name"}}}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items.0.name":"first item name"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items":{"0":{"name":"first item name"}}}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items":[{"name":"first item name"}]}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items.*.name":"item name","items.0.name":"first item name"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{},{"en":{"items.0.name":"first item name","items.*.name":"item name"}},"en"]',
    // A custom attribute against a line, each under the other key.
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.*.name":"custom item name"},{"en":{"items.0.name":"first item line"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.0.name":"custom first item"},{"en":{"items.*.name":"item line"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.*.name":"custom item name"},{"en":{"items.*.name":"item line"}},"en"]',
    '[{"items":[{"id":1},{"id":2}]},{"items.*.name":"required"},{"items.*.name":""},{"en":{"items.*.name":"item line"}},"en"]',
    // The name made from a wildcard field, and from the same key written
    // without a wildcard.
    '[{"items":[{"id":1}]},{"items.*.first_name":"required"},{},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.firstName":"required"},{},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.first_name":"required"},{},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.firstName":"required"},{},{},"en"]',
    // A key with a wildcard that is not the rule key.
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"*.*.name":"any name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"en":{"items.*.*":"any item field"}},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.*":"any item field","items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.*.name":"item name","items.*.*":"any item field"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{"items.*.name":"item name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{},{"en":{"items.*.name":"item name"}},"en"]',
    '[{"items":[{"id":1}]},{"items.0.name":"required"},{"items.0.name":"first item name"},{},"en"]',
    // Two wildcards, and the keys of a map.
    '[{"groups":[{"items":[{"id":1}]}]},{"groups.*.items.*.name":"required"},{},{},"en"]',
    '[{"groups":[{"items":[{"id":1}]}]},{"groups.*.items.*.name":"required"},{"groups.*.items.*.name":"grouped name"},{},"en"]',
    '[{"groups":[{"items":[{"id":1}]}]},{"groups.*.items.*.name":"required"},{},{"en":{"groups.*.items.*.name":"grouped name"}},"en"]',
    '[{"groups":[{"items":[{"id":1}]}]},{"groups.*.items.*.name":"required"},{},{"en":{"groups.0.items.0.name":"first grouped name"}},"en"]',
    '[{"people":{"ann":{"id":1}}},{"people.*.name":"required"},{},{"en":{"people.*.name":"person name","people.ann.name":"name of Ann"}},"en"]',

    // A second locale: the translator is in `fr` and falls back to `en`.
    '[{},{"title":"required"},{},{"fr":{"title":"titre"}},"fr"]',
    '[{},{"title":"required"},{},{"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"title":"titre"},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"name":"nom"},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"title":"titre"}},"en"]',
    '[{},{"title":"required"},{},{"fr":{},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"title":""},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{},{"fr":{"title":{"a":"b"}},"en":{"title":"heading"}},"fr"]',
    '[{},{"title":"required"},{"title":"headline"},{"fr":{"title":"titre"},"en":{"title":"heading"}},"fr"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"fr":{"items.*.name":"nom"}},"fr"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"fr":{"items.0.name":"premier nom"},"en":{"items.*.name":"item name"}},"fr"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"en":{"items.*.name":"item name"}},"fr"]',

    // The other field of `same`: named like the field itself.
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{},{},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{"other_field":"custom other"},{},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{"other_field":"custom other"},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{"first_field":"custom first"},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{},{"en":{"first_field":"first line","other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{"other_field":""},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{},{"fr":{"other_field":"autre"}},"fr"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"same:other_field"},{},{"en":{"other_field":"other line"}},"fr"]',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{},"en"]',
    '[{"firstField":"x","otherField":"y"},{"firstField":"same:otherField"},{},{"en":{"otherField":"other line"}},"en"]',
    // `required_if`, `required_with` (a list of fields) and `after`.
    '[{"other_field":1},{"first_field":"required_if:other_field,1"},{},{},"en"]',
    '[{"other_field":1},{"first_field":"required_if:other_field,1"},{"other_field":"custom other"},{},"en"]',
    '[{"other_field":1},{"first_field":"required_if:other_field,1"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":1},{"first_field":"required_if:other_field,1"},{"other_field":"custom other"},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":1},{"first_field":"required_if:other_field,1"},{},{"en":{"first_field":"first line","other_field":"other line"}},"en"]',
    '[{"other_field":"x"},{"first_field":"required_with:other_field,third_field"},{},{},"en"]',
    '[{"other_field":"x"},{"first_field":"required_with:other_field,third_field"},{"other_field":"custom other"},{"en":{"third_field":"third line"}},"en"]',
    '[{"other_field":"x"},{"first_field":"required_with:other_field,third_field"},{},{"en":{"other_field":"other line","third_field":"third line"}},"en"]',
    '[{"end_date":"2020-01-01","start_date":"2021-01-01"},{"end_date":"after:start_date"},{},{},"en"]',
    '[{"end_date":"2020-01-01","start_date":"2021-01-01"},{"end_date":"after:start_date"},{},{"en":{"start_date":"opening day"}},"en"]',
    '[{"end_date":"2020-01-01","start_date":"2021-01-01"},{"end_date":"after:start_date"},{"start_date":"custom opening"},{"en":{"start_date":"opening day","end_date":"closing day"}},"en"]',
    // The other field of a wildcard rule: its key of the same item.
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{},{},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{"items.*.b":"item b"},{},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{"items.0.b":"first b"},{},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{"items.*.b":"item b","items.0.b":"first b"},{},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{},{"en":{"items.*.b":"line b"}},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{},{"en":{"items.0.b":"first line b"}},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{},{"en":{"items.*.b":"line b","items.0.b":"first line b"}},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{"items.*.b":"item b"},{"en":{"items.0.b":"first line b"}},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{"items.0.b":"first b"},{"en":{"items.*.b":"line b"}},"en"]',
    '[{"items":[{"a":"x","b":"y"}]},{"items.*.a":"same:items.*.b"},{},{"en":{"items.*.a":"line a","items.*.b":"line b"}},"en"]',
    // The other field with an underscore: without a rule of its own, and
    // with one.
    '[{"items":[{"a":"x","other_b":"y"}]},{"items.*.a":"same:items.*.other_b"},{},{},"en"]',
    '[{"items":[{"a":"x","other_b":"y"}]},{"items.*.a":"same:items.*.other_b","items.*.other_b":"string"},{},{},"en"]',
    '[{"items":[{"a":"x","other_b":"y"}]},{"items.*.a":"same:items.*.other_b","items.*.other_b":"string"},{},{"en":{"items.*.other_b":"line b"}},"en"]',
    // `in_array` names its list as written, with the wildcard.
    '[{"items":[{"a":"z"}],"allowed":["x"]},{"items.*.a":"in_array:allowed.*"},{},{},"en"]',
    '[{"items":[{"a":"z"}],"allowed":["x"]},{"items.*.a":"in_array:allowed.*"},{"allowed.*":"allowed values"},{},"en"]',
    '[{"items":[{"a":"z"}],"allowed":["x"]},{"items.*.a":"in_array:allowed.*"},{},{"en":{"allowed.*":"allowed line"}},"en"]',
    '[{"items":[{"a":"z"}],"allowed_list":["x"]},{"items.*.a":"in_array:allowed_list.*"},{},{},"en"]',

    // An empty custom name for the item beside one for the rule key: the
    // lines of the item are read before the custom name of the rule key.
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.0.name":"","items.*.name":"custom item name"},{"en":{"items.*.name":"item line"}},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.0.name":"","items.*.name":"custom item name"},{"en":{"items.0.name":"first item line"}},"en"]',
    // The other field of more rules, named by its line in each; `gt` names
    // it only when it has no value.
    '[{"start_date":"2021-01-01","end_date":"2020-01-01"},{"end_date":"date_equals:start_date"},{},{"en":{"start_date":"opening day"}},"en"]',
    '[{"items":[{"a":"2020-01-01","b":"2021-01-01"}]},{"items.*.a":"date_equals:items.*.b"},{},{"en":{"items.*.b":"line b"}},"en"]',
    '[{"end_date":"2022-01-01","start_date":"2021-01-01"},{"end_date":"before_or_equal:start_date"},{},{"en":{"start_date":"opening day"}},"en"]',
    '[{"amount":5},{"amount":"numeric|gt:other_amount"},{},{"en":{"other_amount":"other line"}},"en"]',
    '[{"amount":5,"other_amount":9},{"amount":"numeric|gt:other_amount"},{},{"en":{"other_amount":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"x"},{"first_field":"different:other_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y","third_field":"z"},{"first_field":"prohibits:other_field,third_field"},{"third_field":"custom third"},{"en":{"other_field":"other line"}},"en"]',
    '[{},{"first_field":"required_without_all:other_field,third_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"first_field":"x","other_field":"y"},{"first_field":"missing_with:other_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"y"},{"first_field":"present_with:other_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"a"},{"first_field":"required_unless:other_field,b"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"a","first_field":"no"},{"first_field":"accepted_if:other_field,a"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"a","first_field":"x"},{"first_field":"prohibited_if:other_field,a"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"yes"},{"first_field":"required_if_accepted:other_field"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"other_field":"a","first_field":"x"},{"first_field":"missing_unless:other_field,b"},{},{"en":{"other_field":"other line"}},"en"]',
    '[{"password":"a","password_confirmation":"b"},{"password":"confirmed"},{},{"en":{"password":"secret word","password_confirmation":"repeat"}},"en"]',
    // The list of `in_array` with a rule of its own, and a custom name under
    // a key with a wildcard for a field written without one.
    '[{"items":[{"a":"z"}],"allowed_list":["x"]},{"items.*.a":"in_array:allowed_list.*","allowed_list.*":"string"},{},{},"en"]',
    '[{"first_field":"x","items":[{"b":"y"}]},{"first_field":"same:items.0.b"},{"items.*.b":"item b"},{},"en"]',
    // A line that is false, true or 0.0.
    '[{},{"title":"required"},{},{"en":{"title":false}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":true}},"en"]',
    '[{},{"title":"required"},{},{"en":{"title":0.0}},"en"]',
    // Fields named 0 and 1.5.
    '[{},{"0":"required"},{},{},"en"]',
    '[{},{"0":"required"},{},{"en":{"0":"zero"}},"en"]',
    '[{},{"1.5":"required"},{},{"en":{"1.5":"one five"}},"en"]',
    // A field and a field under it, both with lines; a nested line asked
    // for by its parent; a key of the data that holds a dot.
    '[{"user":{"id":1}},{"user":"string","user.name":"required"},{},{"en":{"user":"member","user.name":"member name"}},"en"]',
    '[{},{"user":"required"},{},{"en":{"user":{"name":"nested"}}},"en"]',
    '[{"a.b":null},{"*":"required"},{},{"en":{"a":{"b":"nested line"}}},"en"]',
    // The rule key's own round: the item's name or line is empty, and only
    // the other kind has an entry under the rule key.
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{"items.0.name":"","items.*.name":"custom item name"},{},"en"]',
    '[{"items":[{"id":1}]},{"items.*.name":"required"},{},{"en":{"items.0.name":"","items.*.name":"item line"}},"en"]',
];

$flags = JSON_PRESERVE_ZERO_FRACTION | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE;
$rows = [];
foreach ($cases as $case) {
    [$data, $rules, $custom, $translations, $locale] = json_decode($case, true, 512, JSON_THROW_ON_ERROR);
    $loader = new ArrayLoader();
    $lines = $english;
    if (array_key_exists('en', $translations)) {
        $lines['attributes'] = $translations['en'];
    }
    $loader->addMessages('en', 'validation', $lines);
    foreach ($translations as $language => $attributes) {
        if ($language !== 'en') {
            $loader->addMessages($language, 'validation', ['attributes' => $attributes]);
        }
    }
    $translator = new Translator($loader, $locale);
    $translator->setFallback('en');
    $validator = (new Factory($translator, new Container()))->make($data, $rules, [], $custom);
    $errors = $validator->errors()->toArray();
    // The case as written, then its errors.
    $rows[] = substr($case, 0, -1).','.json_encode((object) $errors, $flags).']';
}

echo "{\n";
echo '  "laravel": '.json_encode(ltrim(Composer\InstalledVersions::getPrettyVersion('laravel/framework'), 'v')).",\n";
echo '  "php": '.json_encode(PHP_VERSION).",\n";
echo "  \"rows\": [\n";
foreach ($rows as $i => $row) {
    echo '    '.$row.($i + 1 < count($rows) ? ',' : '')."\n";
}
echo "  ]\n}\n";
