package routes

import (
	"github.com/commandlinecoding/elephant/server/controllers"
	"github.com/commandlinecoding/elephant/server/middlewares"
	"github.com/go-chi/chi/v5"
)

// DeviceLinkRoute is how a new device is added to an account. The new device has
// no account yet, so its two routes need no sign-in, and are limited per address
// instead: asking costs a row, and polling is how it learns it was approved.
func DeviceLinkRoute(router chi.Router) {
	askLimiter := middlewares.NewRateLimiter(1.0/10, 5).
		WithMessage("Too many link requests. Please wait a moment and try again.")
	// A phone polls every couple of seconds for the five minutes the request
	// lives, so this has to allow that, and no more.
	pollLimiter := middlewares.NewRateLimiter(1, 6).
		WithMessage("Checking too often. Please wait a moment.")
	approveLimiter := middlewares.NewRateLimiter(1.0/2, 10).
		WithMessage("Too many attempts. Please wait a moment and try again.")

	router.With(askLimiter.Limit).Post("/", controllers.HandleCreateLink)
	router.With(pollLimiter.Limit).Post("/{id}/poll", controllers.HandlePollLink)

	router.Group(func(r chi.Router) {
		r.Use(middlewares.AuthGuard)
		r.With(approveLimiter.Limit).Get("/{id}", controllers.HandleGetLink)
		r.With(approveLimiter.Limit).Post("/{id}/approve", controllers.HandleApproveLink)
	})
}
