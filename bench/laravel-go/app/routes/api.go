// Package routes holds the endpoints of bench/lib/bench_app.dart
// (scenarios 1-6 and 14), as bench/laravel/overlay/routes/api.php does.
package routes

import (
	"go.laravel.com/auth"
	"go.laravel.com/config"
	"go.laravel.com/middleware"
	"go.laravel.com/routing"
	"go.laravel.com/web"

	"app/handlers/apitokens"
	"app/handlers/posts"
	"app/handlers/sessions"
	"app/handlers/users"
)

func API(route *routing.Router, cfg *config.Config) {
	// Scenario 5: a limit high enough never to trigger, as in Daravel.
	throttle := middleware.ThrottlePerMinute(1 << 30)

	route.Get("/users/{id}", users.Show)
	route.Post("/users", users.Store)
	route.Get("/posts", posts.Index)
	route.Get("/throttled", func(*web.Request) *web.Response {
		return web.Text("ok")
	}).Middleware(throttle)
	route.Post("/login", sessions.Login)

	// Scenario 14: a token of the personal_access_tokens table Daravel
	// seeds, the rate limiter and a cache read per request.
	route.Middleware(auth.Via(apitokens.User), throttle).Get("/session", sessions.Show)
}
