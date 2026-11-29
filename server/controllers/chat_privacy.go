package controllers

import (
	"encoding/json"
	"log"
	"net/http"
	"strings"

	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/go-chi/chi/v5"
)

// HandleListChatPrivacy handles GET /api/users/me/chat-privacy: the people
// the signed-in user has a different setting for.
func HandleListChatPrivacy(w http.ResponseWriter, r *http.Request) {
	uid, ok := settingsUser(w, r)
	if !ok {
		return
	}
	list, err := repository.NewChatPrivacyRepository().ListForOwner(r.Context(), uid)
	if err != nil {
		log.Printf("chat privacy: could not list: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to load your chat settings"})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: list})
}

// HandleSetChatPrivacy handles PUT /api/users/me/chat-privacy/{userId}: what
// this person lets that one person see. A field that is null (or left out)
// follows the global setting. All null removes the override.
func HandleSetChatPrivacy(w http.ResponseWriter, r *http.Request) {
	uid, ok := settingsUser(w, r)
	if !ok {
		return
	}
	peer := chi.URLParam(r, "userId")
	if !uuidPattern.MatchString(peer) {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid user ID"})
		return
	}
	if strings.EqualFold(peer, uid) {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "You can't set this for yourself"})
		return
	}

	var body struct {
		OnlineStatus *string `json:"online_status"`
		ReadReceipts *bool   `json:"read_receipts"`
		Typing       *bool   `json:"typing"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid payload syntax"})
		return
	}
	if body.OnlineStatus != nil && !repository.ValidAudience(*body.OnlineStatus) {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "online_status must be \"everyone\", \"contacts\" or \"nobody\""})
		return
	}

	override := repository.ChatPrivacy{
		UserID:       peer,
		OnlineStatus: body.OnlineStatus,
		ReadReceipts: body.ReadReceipts,
		Typing:       body.Typing,
	}
	if err := repository.NewChatPrivacyRepository().Set(r.Context(), uid, peer, override); err != nil {
		log.Printf("chat privacy: could not save: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to save the chat setting"})
		return
	}
	if override.Empty() {
		writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: nil})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: override})
}

// HandleDeleteChatPrivacy handles DELETE /api/users/me/chat-privacy/{userId}:
// that person goes back to the global settings.
func HandleDeleteChatPrivacy(w http.ResponseWriter, r *http.Request) {
	uid, ok := settingsUser(w, r)
	if !ok {
		return
	}
	peer := chi.URLParam(r, "userId")
	if !uuidPattern.MatchString(peer) {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid user ID"})
		return
	}
	if err := repository.NewChatPrivacyRepository().Delete(r.Context(), uid, peer); err != nil {
		log.Printf("chat privacy: could not delete: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to remove the chat setting"})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: nil})
}
