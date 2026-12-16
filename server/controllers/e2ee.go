package controllers

import (
	"encoding/json"
	"net/http"

	"github.com/commandlinecoding/elephant/server/middlewares"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
)

// ownDeviceID returns the id of the device making the request, which is the
// only device a session may upload keys for or set features on. An empty id
// means "this device". A session of one device can't touch another's keys, so
// a linked device can't overwrite the first device's. It answers 403 and
// returns false for anyone else's.
func ownDeviceID(w http.ResponseWriter, r *http.Request, uid, asked string) (string, bool) {
	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	number, err := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), uid, sid)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to find this device"})
		return "", false
	}
	own := repository.DeviceIDFor(number)
	if asked != "" && asked != own {
		w.WriteHeader(http.StatusForbidden)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "This device can only change its own keys"})
		return "", false
	}
	return own, true
}

func HandleUploadE2EEKeys(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)

	var req models.UploadKeysReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Malformatted JSON configuration payload structure"})
		return
	}

	var ok bool
	if req.DeviceID, ok = ownDeviceID(w, r, uid, req.DeviceID); !ok {
		return
	}

	svc := services.NewE2EEService()
	if err := svc.UploadKeys(r.Context(), uid, req); err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_, lowKeys, _ := svc.CheckKeysExhaustion(r.Context(), uid, req.DeviceID)

	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(models.JSONResponse{
		Success: true,
		Data: map[string]interface{}{
			"message":         "Prekey cryptographical parameters saved successfully",
			"requires_refill": lowKeys,
		},
	})
}

func HandleGetPrekeyBundle(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	targetUID := chi.URLParam(r, "userId")
	deviceID := r.URL.Query().Get("device_id")

	if targetUID == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Target Identity validation token reference required"})
		return
	}

	if deviceID == "" {
		deviceID = "main"
	}

	svc := services.NewE2EEService()
	bundle, err := svc.GetBundle(r.Context(), targetUID, deviceID)
	if err != nil {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: bundle})
}

// HandleGetPrekeyBundles handles GET /api/e2ee/bundles/{userId}: a bundle for
// each of the person's devices, so a message can be encrypted for all of them.
// (GET /api/e2ee/bundle/{userId} returns the one device and keeps its shape.)
func HandleGetPrekeyBundles(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	targetUID := chi.URLParam(r, "userId")

	svc := services.NewE2EEService()
	bundles, err := svc.GetBundles(r.Context(), targetUID)
	if err != nil || len(bundles) == 0 {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "device keys not found for target identity profile"})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: map[string]interface{}{"devices": bundles}})
}

func HandleSetVerification(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)

	var req models.VerifyContactReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid JSON payload structure"})
		return
	}

	svc := services.NewE2EEService()
	if err := svc.SetVerification(r.Context(), uid, req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{
		Success: true,
		Data:    map[string]interface{}{"message": "Contact verification status updated"},
	})
}

func HandleGetVerificationStatus(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	targetUID := chi.URLParam(r, "userId")

	svc := services.NewE2EEService()
	resp, err := svc.GetVerification(r.Context(), uid, targetUID)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: resp})
}

func HandleResetKeys(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)

	var req models.ResetKeysReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid JSON request payload"})
		return
	}

	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	device, err := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), uid, sid)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to find this device"})
		return
	}

	svc := services.NewE2EEService()
	if err := svc.ResetKeys(r.Context(), uid, req.Password, device); err != nil {
		if respondIfBusy(w, err) {
			return
		}
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{
		Success: true,
		Data: map[string]interface{}{
			"message": "All encryption keys wiped successfully. Please re-generate and upload a new prekey bundle.",
		},
	})
}

// HandleSetDeviceFeatures handles PUT /api/e2ee/features: a device says what
// it supports (such as "group_e2ee"), without uploading keys. The app does
// this on every start, so a device that updated is counted from then on.
func HandleSetDeviceFeatures(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)

	var req models.FeaturesReq
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid payload syntax"})
		return
	}
	var ok bool
	if req.DeviceID, ok = ownDeviceID(w, r, uid, req.DeviceID); !ok {
		return
	}

	found, err := repository.NewE2EERepository().SetFeatures(r.Context(), uid, req.DeviceID, req.Features)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to save what this device supports"})
		return
	}
	if !found {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "This device has not uploaded its keys yet"})
		return
	}
	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: repository.CleanFeatures(req.Features)})
}
