package users

import (
	"context"

	"go.laravel.com/db"
	"go.laravel.com/model"
	"go.laravel.com/validation"
	"go.laravel.com/validation/rule"
	"go.laravel.com/web"

	"app/models"
)

// Show is scenario 2: one row by primary key, as JSON.
func Show(r *web.Request) *web.Response {
	user, err := model.FromRoute[models.User](r, "id")
	if err != nil {
		return web.Fail(err)
	}

	return web.JSON(user)
}

// StoreUser holds the rules of bench/lib/bench_app.dart: `required|string|
// max:255` and `required|email|max:255`. A string field accepts only text,
// so there is no rule for `string`.
type StoreUser struct {
	Name  string `json:"name"`
	Email string `json:"email"`
}

func (f *StoreUser) Rules() validation.Rules {
	return validation.For(f,
		rule.Field(&f.Name, rule.Required, rule.Max(255)),
		rule.Field(&f.Email, rule.Required, rule.Email, rule.Max(255)),
	)
}

// Store is scenario 3: validation, then an insert in a transaction. The
// password is 'x' as in Daravel, so the scenario measures no bcrypt.
func Store(r *web.Request) *web.Response {
	form, err := r.Validate[StoreUser]()
	if err != nil {
		return web.Fail(err)
	}

	user := models.User{Name: form.Name, Email: form.Email, Password: "x"}
	err = db.Transaction(r, func(ctx context.Context) error {
		return model.Create(ctx, &user)
	})
	if err != nil {
		return web.Fail(err)
	}

	return web.Created(user)
}
