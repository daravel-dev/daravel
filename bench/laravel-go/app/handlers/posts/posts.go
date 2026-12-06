package posts

import (
	"go.laravel.com/model"
	"go.laravel.com/web"

	"app/models"
)

// Index is scenario 4: 20 posts with their author and comments, eager
// loaded (three queries).
func Index(r *web.Request) *web.Response {
	posts, err := model.Query[models.Post]().
		With("author", "comments").
		OrderBy("id").
		Limit(20).
		Get(r)
	if err != nil {
		return web.Fail(err)
	}

	return web.JSON(posts)
}
