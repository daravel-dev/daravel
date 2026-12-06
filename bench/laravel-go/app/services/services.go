// Package services holds the benchmark's own settings.
package services

import (
	"context"

	laravel "go.laravel.com"
	"go.laravel.com/config"
)

type Services struct {
	// CacheStore names the cache store of scenario 14 (BENCH_CACHE_STORE):
	// `memory` in each process, or `redis`.
	CacheStore string
	// TrackLastUsedAt (SANCTUM_LAST_USED_AT, as in bench/laravel): whether
	// scenario 14's token guard writes last_used_at.
	TrackLastUsedAt bool
}

func New(env *config.Env, app *laravel.App) Services {
	return Services{
		CacheStore:      env.String("BENCH_CACHE_STORE", "memory"),
		TrackLastUsedAt: env.Bool("SANCTUM_LAST_USED_AT", true),
	}
}

func From(ctx context.Context) *Services {
	return laravel.ServicesOf[*Services](ctx)
}
