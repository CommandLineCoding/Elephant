package models

type JSONResponse struct {
	Success bool        `json:"success"`
	Data    interface{} `json:"data,omitempty"`
	Error   string      `json:"error,omitempty"`
	// ErrorCode names a failure an app can act on, such as "update_required".
	ErrorCode string `json:"error_code,omitempty"`
}