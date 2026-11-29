package controllers

import (
	"log"
	"net/http"

	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
)

// refuseUnsupportedMember answers 409 and returns true if group encryption is
// required and userID's app can't take part in it, so nobody joins a group
// they can't read. If it can't be checked, the answer is no as well.
func refuseUnsupportedMember(w http.ResponseWriter, r *http.Request, userID string) bool {
	if !env.GroupE2EERequired() {
		return false
	}
	supported, err := repository.NewE2EERepository().SupportsGroupE2EE(r.Context(), []string{userID})
	if err != nil {
		log.Printf("groups: could not check group encryption support: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Couldn't check that this person can join"})
		return true
	}
	if !supported[userID] {
		writeJSON(w, http.StatusConflict, models.JSONResponse{
			Success:   false,
			Error:     "This person needs to update Elephant before they can join a group",
			ErrorCode: "update_required",
		})
		return true
	}
	return false
}
