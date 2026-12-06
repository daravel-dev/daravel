// Package bootstrap configures the benchmark application: Laravel Go's
// skeleton (github.com/laravel/go v0.2.0) without its front end, session
// authentication, migrations, queue, schedule and example code. The schema
// is the one Daravel's seeding creates, so there are no migrations to run.
package bootstrap

import (
	"strings"

	laravel "go.laravel.com"
	"go.laravel.com/config"
	"go.laravel.com/db"
	"go.laravel.com/db/postgres"
	"go.laravel.com/db/sqlite"

	"app/routes"
	"app/services"
)

func Options() laravel.Options {
	return laravel.Options{
		Configure: configure,
		Routes: laravel.Routes{
			API:    routes.API,
			Bare:   routes.Bare,
			Health: "/up",
		},
		Drivers:  []db.Driver{sqlite.Driver, postgres.Driver},
		Services: laravel.BuildServices(services.New),
	}
}

// The SQLite driver already waits five seconds for a lock and journals in
// WAL mode; NORMAL sync is the one setting of Daravel's driver it lacks.
func configure(cfg *config.Config, env *config.Env) {
	if strings.HasPrefix(cfg.Database.URL, "sqlite:") {
		cfg.Database.Init = []string{"pragma synchronous = normal"}
	}
}
