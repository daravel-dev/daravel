package routes

import (
	"go.laravel.com/config"
	"go.laravel.com/routing"
	"go.laravel.com/web"
)

// Bare holds scenario 1: no prefix and no middleware group, as in Daravel
// and in bench/laravel.
func Bare(route *routing.Router, cfg *config.Config) {
	route.Get("/ping", func(*web.Request) *web.Response {
		return web.Text("pong")
	})
}
