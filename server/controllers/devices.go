package controllers

import (
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strconv"

	"github.com/commandlinecoding/elephant/server/middlewares"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
)

// deviceContext returns who is asking and which of their devices it is.
func deviceContext(w http.ResponseWriter, r *http.Request) (uid string, device int, ok bool) {
	w.Header().Set("Content-Type", "application/json")
	uid, _ = r.Context().Value(middlewares.UserIDKey).(string)
	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	if uid == "" {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unauthorized context"})
		return "", 0, false
	}
	device, err := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), uid, sid)
	if err != nil {
		log.Printf("devices: could not find the asking device: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to load your devices"})
		return "", 0, false
	}
	return uid, device, true
}

// HandleListDevices lists the devices that can read the account's messages.
func HandleListDevices(w http.ResponseWriter, r *http.Request) {
	uid, current, ok := deviceContext(w, r)
	if !ok {
		return
	}
	devices, err := repository.NewE2EERepository().ListDevices(r.Context(), uid, current)
	if err != nil {
		log.Printf("devices: could not list: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to load your devices"})
		return
	}
	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: devices})
}

// HandleRemoveDevice takes a device off the account and cuts it off at once.
// Removing the device you are on works too, and signs you out.
func HandleRemoveDevice(w http.ResponseWriter, r *http.Request) {
	uid, _, ok := deviceContext(w, r)
	if !ok {
		return
	}

	number, err := strconv.Atoi(chi.URLParam(r, "number"))
	if err != nil || number < 1 || number > 255 {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid device number"})
		return
	}

	switch err := repository.NewE2EERepository().RemoveDevice(r.Context(), uid, number); {
	case errors.Is(err, repository.ErrNoSuchDevice):
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "No such device"})
		return
	case errors.Is(err, repository.ErrLastDevice):
		w.WriteHeader(http.StatusConflict)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "This is your only device, so it can't be removed"})
		return
	case err != nil:
		log.Printf("devices: could not remove: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to remove that device"})
		return
	}

	services.Hub.DisconnectDevice(uid, number)
	services.Hub.PublishDevicesChanged(uid)
	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true})
}
