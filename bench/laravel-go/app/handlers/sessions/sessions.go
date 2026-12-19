package sessions

import (
	"context"
	"fmt"
	"net/http"
	"time"

	"go.laravel.com/auth"
	"go.laravel.com/cache"
	"go.laravel.com/web"

	"app/models"
	"app/services"
)

// Login is scenario 6: find the user and verify the seeded bcrypt hash, as
// Daravel's Auth.retrieveByCredentials does. No session starts.
func Login(r *web.Request) *web.Response {
	user, err := auth.Validate[models.User](r, "user1@bench.test", "bench-password")
	if err != nil {
		return web.Fail(err)
	}
	if user == nil {
		return web.JSON(map[string]string{"message": "Invalid credentials."}).
			WithStatus(http.StatusUnprocessableEntity)
	}

	return web.JSON(map[string]bool{"ok": true})
}

type session struct {
	ID   int64  `json:"id"`
	Name string `json:"name"`
}

// Show is scenario 14's handler: the token's user, remembered for a minute
// in the cache store BENCH_CACHE_STORE names.
func Show(r *web.Request) *web.Response {
	user := r.User[models.User]()

	value, err := cache.Use(services.From(r).CacheStore).Remember(
		r,
		fmt.Sprintf("session:%d", user.ID),
		time.Minute,
		func(context.Context) (session, error) {
			return session{ID: user.ID, Name: user.Name}, nil
		},
	)
	if err != nil {
		return web.Fail(err)
	}

	return web.JSON(value)
}
