<?php

// Sanctum's published defaults, plus `last_used_at` (read by
// SanctumServiceProvider as config('sanctum.last_used_at', true)): Sanctum
// saves last_used_at on every authenticated request unless it is false, and
// Eloquent sends the UPDATE only when the time differs to the second from
// the row it read. SANCTUM_LAST_USED_AT=false is nearer to Daravel, which
// writes it when the row has no time yet or its time is a minute or more
// old.
return [
    'stateful' => [],
    'guard' => ['web'],
    'expiration' => null,
    'token_prefix' => '',
    'last_used_at' => env('SANCTUM_LAST_USED_AT', true),
    'middleware' => [],
];
