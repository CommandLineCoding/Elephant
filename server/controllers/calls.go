package controllers

import (
	"net/http"
	"time"

	"github.com/commandlinecoding/elephant/server/middlewares"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
)

// HandleICEServers handles GET /api/calls/ice-servers: the STUN and TURN
// servers for a call, with TURN credentials that expire after ttl seconds.
// The app asks for them each time a call starts.
func HandleICEServers(w http.ResponseWriter, r *http.Request) {
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: map[string]interface{}{
		"ice_servers": services.ICEServers(r.Context(), uid),
		"ttl":         int(services.ICECredentialTTL.Seconds()),
	}})
}

// HandlePendingCall handles GET /api/calls/pending: the call ringing for you,
// if any. The app asks when a push wakes it, to show who is calling before it
// has connected. With no call ringing, data is absent.
func HandlePendingCall(w http.ResponseWriter, r *http.Request) {
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	callID, callerID, ok := services.PendingCall(uid)
	groupID, groupName := "", ""
	if !ok {
		// No one-to-one call: a call going in one of the person's groups.
		callID, groupID, callerID, ok = services.PendingGroupCall(r.Context(), uid)
		if !ok {
			writeJSON(w, http.StatusOK, models.JSONResponse{Success: true})
			return
		}
		if group, err := repository.NewGroupRepository().GetByID(r.Context(), groupID); err == nil && group != nil {
			groupName = group.Name
		}
	}
	name := ""
	if caller, err := repository.NewUserRepository().FindByID(r.Context(), callerID); err == nil && caller != nil {
		name = caller.DisplayName
	}
	data := map[string]string{
		"call_id":             callID,
		"caller_id":           callerID,
		"caller_display_name": name,
	}
	if groupID != "" {
		data["group_id"] = groupID
		data["group_name"] = groupName
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: data})
}

// HandleDeclineCall handles POST /api/calls/{id}/decline: the callee turns
// down a call that is ringing, without a WebSocket. The Decline button on the
// call notification uses it while the app is closed. It answers 200 either
// way: a call that has already ended is nothing to complain about.
func HandleDeclineCall(w http.ResponseWriter, r *http.Request) {
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	id := chi.URLParam(r, "id")
	if id == "" || len(id) > 64 {
		writeJSON(w, http.StatusBadRequest, models.JSONResponse{Success: false, Error: "Invalid call ID"})
		return
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: map[string]bool{
		"declined": services.DeclineCall(uid, id),
	}})
}

// HandleMissedCalls handles GET /api/calls/missed: calls the person missed
// while their app was closed, for a "Missed call" notification. They stay
// listed until the app connects.
func HandleMissedCalls(w http.ResponseWriter, r *http.Request) {
	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	names := map[string]string{}
	list := []map[string]string{}
	for _, m := range services.MissedCallsFor(uid) {
		name, seen := names[m.CallerID]
		if !seen {
			if caller, err := repository.NewUserRepository().FindByID(r.Context(), m.CallerID); err == nil && caller != nil {
				name = caller.DisplayName
			}
			names[m.CallerID] = name
		}
		list = append(list, map[string]string{
			"call_id":             m.CallID,
			"caller_id":           m.CallerID,
			"caller_display_name": name,
			"at":                  m.At.UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, models.JSONResponse{Success: true, Data: list})
}
