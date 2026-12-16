package controllers

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net/http"

	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
)

const (
	maxLinkBody     = 128 << 10 // the keys of a device and its one-time prekeys
	maxLinkField    = 2048
	maxLinkPrekeys  = 100
	linkSecretBytes = 32
)

// linkOff answers 404 and returns true when this server doesn't let devices be
// linked, as if the endpoints weren't there.
func linkOff(w http.ResponseWriter) bool {
	if env.MultiDevice() {
		return false
	}
	writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "Linking devices is not turned on for this server", ErrorCode: "multi_device_off"})
	return true
}

// hashLinkSecret is what the server keeps of a device's secret.
func hashLinkSecret(secret string) string {
	sum := sha256.Sum256([]byte(secret))
	return hex.EncodeToString(sum[:])
}

func tooLong(fields ...string) bool {
	for _, f := range fields {
		if len(f) > maxLinkField {
			return true
		}
	}
	return false
}

type createLinkReq struct {
	Name           string                 `json:"name"`
	IdentityKey    string                 `json:"identity_key"`
	SignedPrekey   string                 `json:"signed_prekey"`
	Signature      string                 `json:"signature"`
	OneTimePrekeys []models.OneTimeKeyReq `json:"one_time_prekeys"`
	Features       []string               `json:"features"`
}

// HandleCreateLink handles POST /api/devices/link: a new device, with no
// account, asks to be linked. It gets a secret that only it knows and that it
// needs to collect its login, and an ID to show in a QR code.
func HandleCreateLink(w http.ResponseWriter, r *http.Request) {
	if linkOff(w) {
		return
	}
	var req createLinkReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxLinkBody)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid payload"})
		return
	}
	if req.IdentityKey == "" || req.SignedPrekey == "" || req.Signature == "" ||
		tooLong(req.IdentityKey, req.SignedPrekey, req.Signature) || len(req.OneTimePrekeys) > maxLinkPrekeys {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid keys"})
		return
	}
	for _, k := range req.OneTimePrekeys {
		if k.Content == "" || tooLong(k.Content) {
			writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid keys"})
			return
		}
	}

	raw := make([]byte, linkSecretBytes)
	if _, err := rand.Read(raw); err != nil {
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to start linking"})
		return
	}
	secret := base64.RawURLEncoding.EncodeToString(raw)

	id, expires, err := repository.NewE2EERepository().CreateLink(r.Context(), repository.LinkRequest{
		Name: services.CleanDeviceName(req.Name), IdentityKey: req.IdentityKey, SignedPrekey: req.SignedPrekey,
		Signature: req.Signature, OneTimePrekeys: req.OneTimePrekeys, Features: req.Features,
	}, hashLinkSecret(secret))
	if errors.Is(err, repository.ErrTooManyLinks) {
		writeJSON(w, http.StatusServiceUnavailable, models.JSONResponse{Success: false, Error: "Too many devices are being linked right now. Try again in a few minutes."})
		return
	}
	if err != nil {
		log.Printf("device link: could not create: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to start linking"})
		return
	}
	writeJSON(w, http.StatusCreated, models.JSONResponse{Success: true, Data: map[string]interface{}{
		"link_id": id, "secret": secret, "expires_at": expires,
	}})
}

type pollLinkReq struct {
	Secret string `json:"secret"`
}

// HandlePollLink handles POST /api/devices/link/{id}/poll: the new device asks
// whether it was approved. Once it was, the answer carries the device's login,
// and it comes out once.
func HandlePollLink(w http.ResponseWriter, r *http.Request) {
	if linkOff(w) {
		return
	}
	id := chi.URLParam(r, "id")
	var req pollLinkReq
	if !uuidPattern.MatchString(id) || json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<10)).Decode(&req) != nil {
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	}

	repo := repository.NewE2EERepository()
	state, uid, number, name, err := repo.CollectLink(r.Context(), id, hashLinkSecret(req.Secret))
	switch {
	case errors.Is(err, repository.ErrNoSuchLink):
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	case errors.Is(err, repository.ErrLinkGone):
		writeJSON(w, http.StatusGone, models.JSONResponse{Success: false, Error: "This request is over. Start again."})
		return
	case err != nil:
		log.Printf("device link: could not poll: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to check the request"})
		return
	}
	if state == repository.LinkWaiting {
		writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: map[string]interface{}{"status": "pending"}})
		return
	}

	// Approved, and this is the one time it is handed out.
	user, uerr := repository.NewUserRepository().FindByID(r.Context(), uid)
	var tokens *services.TokenPair
	var terr error
	if uerr == nil {
		tokens, terr = services.NewAuthService().StartDeviceSession(r.Context(), uid, name, number)
	}
	if uerr != nil || terr != nil {
		log.Printf("device link: could not start the session: %v %v", uerr, terr)
		_ = repo.UncollectLink(r.Context(), id)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to finish linking"})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: map[string]interface{}{
		"status": "approved", "user": user, "tokens": tokens,
		"device_number": number, "device_id": repository.DeviceIDFor(number),
	}})
}

// HandleGetLink handles GET /api/devices/link/{id}: a signed-in device looks at
// a request it scanned, to show what it is about to approve.
func HandleGetLink(w http.ResponseWriter, r *http.Request) {
	if linkOff(w) {
		return
	}
	id := chi.URLParam(r, "id")
	if !uuidPattern.MatchString(id) {
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	}
	view, err := repository.NewE2EERepository().GetLink(r.Context(), id)
	if errors.Is(err, repository.ErrNoSuchLink) {
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	}
	if err != nil {
		log.Printf("device link: could not load: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to load the request"})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: view})
}

// HandleApproveLink handles POST /api/devices/link/{id}/approve: a signed-in
// device that has keys of its own approves the new device.
func HandleApproveLink(w http.ResponseWriter, r *http.Request) {
	if linkOff(w) {
		return
	}
	uid, device, ok := deviceContext(w, r)
	if !ok {
		return
	}
	id := chi.URLParam(r, "id")
	if !uuidPattern.MatchString(id) {
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	}

	repo := repository.NewE2EERepository()
	// Only a device that is on the account can approve another, so a session
	// that never set up its keys can't be used to add one.
	devices, err := repo.ListDevices(r.Context(), uid, device)
	if err != nil {
		log.Printf("device link: could not check the approving device: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to link the device"})
		return
	}
	approving := false
	for _, d := range devices {
		approving = approving || d.Current
	}
	if !approving {
		writeJSON(w, http.StatusForbidden, models.JSONResponse{Success: false, Error: "This device isn't set up yet, so it can't link another"})
		return
	}

	number, err := repo.ApproveLink(r.Context(), uid, id)
	switch {
	case errors.Is(err, repository.ErrNoSuchLink):
		writeJSON(w, http.StatusNotFound, models.JSONResponse{Success: false, Error: "No such request"})
		return
	case errors.Is(err, repository.ErrDeviceLimit):
		writeJSON(w, http.StatusConflict, models.JSONResponse{Success: false, Error: "Your account already has the most devices it can have", ErrorCode: "device_limit"})
		return
	case err != nil:
		log.Printf("device link: could not approve: %v", err)
		writeJSON(w, http.StatusInternalServerError, models.JSONResponse{Success: false, Error: "Failed to link the device"})
		return
	}

	services.Hub.PublishDevicesChanged(uid)
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: map[string]interface{}{"device_number": number}})
}
