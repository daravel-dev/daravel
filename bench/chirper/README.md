# Chirper

The API of Laravel's Chirper benchmark
([the post](https://laravel.com/blog/laravel-rust-benchmark)) written with
Daravel, created with `dartisan new chirper --template=minimal` and
`dartisan make:model`, on the packages published on pub.dev (exact
versions, `pubspec.lock`). `../chirper-run/` measures it next to Laravel's
PHP, Go and Rust apps; see [bench/README.md](../README.md#laravels-chirper-benchmark).

- `GET /api/v1/chirps`: 50 chirps a page, newest first, each with its
  author, in Laravel's paginator JSON.
- `GET /api/v1/chirps/{chirp}`: one chirp with its author (route model
  binding).
- `GET /up`: the health check.

```bash
dart pub get
dart run bin/dartisan.dart migrate   # the tables, 10 authors and 200 chirps
dart run bin/dartisan.dart serve
dart test
docker build -t chirper .            # what the benchmark runs
```

`DARAVEL_ENGINE=native` serves with the native engine (`daravel_native`), which
`bootstrap/app.dart` registers; without it `dart:io` does. The benchmark
measures both, from one image.
