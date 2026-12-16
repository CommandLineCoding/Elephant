package controllers

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/commandlinecoding/elephant/server/env"
	"github.com/commandlinecoding/elephant/server/middlewares"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
)

type SendMessageReq struct {
	ReceiverID       string `json:"receiver_id"`
	Content          string `json:"content"`
	ReplyToMessageID string `json:"reply_to_message_id,omitempty"`
}

func HandleSendMessage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	senderID, ok := r.Context().Value(middlewares.UserIDKey).(string)
	if !ok {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unauthorized context"})
		return
	}

	var req SendMessageReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid json payload structure"})
		return
	}

	if req.ReceiverID == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Receiver identity token required"})
		return
	}

	// This route carries one ciphertext, so it can't serve an account with
	// several devices: the message would reach only one of them.
	if many, err := services.MultiDeviceInvolved(r.Context(), senderID, req.ReceiverID); err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to send the message"})
		return
	} else if many {
		w.WriteHeader(http.StatusConflict)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Update Elephant to message this person", ErrorCode: "update_required"})
		return
	}

	svc := services.NewMessageService()
	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	senderDevice, derr := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), senderID, sid)
	if derr != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to send the message"})
		return
	}
	msg, isRequest, err := svc.SendMessage(r.Context(), senderID, req.ReceiverID, req.Content, req.ReplyToMessageID, senderDevice)
	if errors.Is(err, services.ErrDroppedForBlock) {
		// Answer as if it was sent, so the sender can't tell they're blocked.
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: msg})
		return
	}
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	// This path has no live delivery, so a recipient who isn't connected needs
	// a push ping to know to fetch.
	// A message request wakes nobody.
	if !isRequest && !services.Hub.IsOnline(req.ReceiverID) {
		services.Push.NotifyUsers([]string{req.ReceiverID})
	}

	w.WriteHeader(http.StatusCreated)
	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: msg})
}

func HandleGetChatHistory(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)
	targetUser := r.URL.Query().Get("with")
	beforeStr := r.URL.Query().Get("before")
	limitStr := r.URL.Query().Get("limit")

	if targetUser == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Missing target 'with' user query constraint"})
		return
	}

	limit, _ := strconv.Atoi(limitStr)
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	before := time.Now().Add(time.Minute)
	if beforeStr != "" {
		if t, err := time.Parse(time.RFC3339, beforeStr); err == nil {
			before = t
		}
	}

	repo := repository.NewMessageRepository()
	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	device, derr := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), uid, sid)
	if derr != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to pull chat logs"})
		return
	}
	history, err := repo.GetChatHistory(r.Context(), uid, device, targetUser, before, limit)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to pull chat logs"})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: history})
}

func HandleGetConversations(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	uid, ok := r.Context().Value(middlewares.UserIDKey).(string)
	if !ok {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unauthorized context"})
		return
	}

	sid, _ := r.Context().Value(middlewares.SessionIDKey).(string)
	device, derr := repository.NewRefreshTokenRepository().SessionDevice(r.Context(), uid, sid)
	if derr != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to compile inbox conversations"})
		return
	}

	repo := repository.NewMessageRepository()
	list, err := repo.GetConversations(r.Context(), uid, device)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to compile inbox conversations"})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: list})
}

type ReadReceiptReq struct {
	SenderID string `json:"sender_id"`
}

func HandleMarkRead(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	uid, _ := r.Context().Value(middlewares.UserIDKey).(string)

	var req ReadReceiptReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid payload layout"})
		return
	}

	if req.SenderID == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Sender identification missing"})
		return
	}

	// A request that isn't accepted yet isn't marked read: the sender would see it.
	if services.PendingRequestFrom(r.Context(), uid, req.SenderID) {
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: "Target messages marked read successfully"})
		return
	}

	repo := repository.NewMessageRepository()
	if err := repo.MarkAsRead(r.Context(), uid, req.SenderID); err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to clear unread receipts"})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: "Target messages marked read successfully"})
}

type EditMessageReq struct {
	Content string `json:"content"`
}

func HandleEditMessage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	uid, ok := r.Context().Value(middlewares.UserIDKey).(string)
	if !ok {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unauthorized context"})
		return
	}

	msgID := chi.URLParam(r, "id")
	if msgID == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Message ID required"})
		return
	}

	var req EditMessageReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid json payload structure"})
		return
	}

	content := strings.TrimSpace(req.Content)
	if content == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Content cannot be empty"})
		return
	}

	repo := repository.NewMessageRepository()
	msg, err := repo.GetMessageByID(r.Context(), msgID)
	if err != nil {
		if strings.Contains(err.Error(), "db error") {
			w.WriteHeader(http.StatusInternalServerError)
			_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Message not found"})
		return
	}

	if msg.SenderID != uid {
		w.WriteHeader(http.StatusForbidden)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "You can only edit your own messages"})
		return
	}

	if msg.DeletedAt != nil {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Message not found"})
		return
	}

	// With group encryption required, an edit of a group message must be
	// encrypted too, or it would put plaintext where it is refused.
	if msg.GroupID != "" && env.GroupE2EERequired() && !models.IsSenderKeyEnvelope(content) {
		writeJSON(w, http.StatusConflict, models.JSONResponse{
			Success:   false,
			Error:     "Update Elephant to keep chatting in groups",
			ErrorCode: "update_required",
		})
		return
	}

	// An edit is one new ciphertext, which can't reach every device of an
	// account that has several. Until edits carry a copy for each device, they
	// are refused for such a conversation instead of reaching only one.
	if msg.GroupID == "" {
		if many, merr := services.MultiDeviceInvolved(r.Context(), msg.SenderID, msg.ReceiverID); merr != nil {
			w.WriteHeader(http.StatusInternalServerError)
			_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to update message"})
			return
		} else if many {
			writeJSON(w, http.StatusConflict, models.JSONResponse{
				Success:   false,
				Error:     "Editing isn't available in a chat with an account that has several devices yet",
				ErrorCode: "update_required",
			})
			return
		}
	}

	if time.Since(msg.CreatedAt) > 15*time.Minute {
		w.WriteHeader(http.StatusForbidden)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Message can no longer be edited (15 minute window expired)"})
		return
	}

	updatedMsg, err := repo.UpdateMessage(r.Context(), msgID, content)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to update message"})
		return
	}

	services.Hub.PublishMessageEdit(r.Context(), updatedMsg)

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: updatedMsg})
}

// HandleAcceptRequest accepts a message request: the conversation becomes an
// ordinary one, and the other person can see when the user reads and is around.
func HandleAcceptRequest(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	uid, ok := r.Context().Value(middlewares.UserIDKey).(string)
	if !ok {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unauthorized context"})
		return
	}

	senderID := chi.URLParam(r, "userId")
	if !uuidPattern.MatchString(senderID) {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid user id"})
		return
	}

	accepted, err := services.AcceptRequest(r.Context(), uid, senderID)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to accept the request"})
		return
	}
	if !accepted {
		w.WriteHeader(http.StatusNotFound)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "No message request from this user"})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: map[string]any{"user_id": senderID}})
}
