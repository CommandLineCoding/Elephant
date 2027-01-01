package controllers

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math/big"
	"net/http"
	"net/url"
	"regexp"
	"strings"

	"github.com/commandlinecoding/elephant/server/config"
	"github.com/commandlinecoding/elephant/server/models"
	"github.com/commandlinecoding/elephant/server/repository"
	"github.com/commandlinecoding/elephant/server/services"
	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5"
)

// respondIfBusy answers 503 with a Retry-After and reports true when err says
// too many password hashes are already running.
func respondIfBusy(w http.ResponseWriter, err error) bool {
	if !errors.Is(err, services.ErrServerBusy) {
		return false
	}
	w.Header().Set("Retry-After", "2")
	w.WriteHeader(http.StatusServiceUnavailable)
	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: services.ErrServerBusy.Error()})
	return true
}

type RegisterReq struct {
	Username    string `json:"username"`
	DisplayName string `json:"display_name"`
	Password    string `json:"password"`

	// DeviceName is what the app calls this phone, shown in "Signed-in devices".
	DeviceName string `json:"device_name"`
}

func HandleRegister(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	var req RegisterReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid payload syntax"})
		return
	}

	svc := services.NewUserService()
	user, err := svc.Register(r.Context(), req.Username, req.DisplayName, req.Password)
	if errors.Is(err, services.ErrRegistrationClosed) {
		w.WriteHeader(http.StatusForbidden)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Registration is closed on this server"})
		return
	}
	if respondIfBusy(w, err) {
		return
	}
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	tokens, err := services.NewAuthService().StartSession(r.Context(), user.ID, req.DeviceName)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Failed to securely record registration token metrics"})
		return
	}

	w.WriteHeader(http.StatusCreated)
	_ = json.NewEncoder(w).Encode(models.JSONResponse{
		Success: true,
		Data: map[string]interface{}{
			"user":   user,
			"tokens": tokens,
		},
	})
}

type LoginReq struct {
	Username   string `json:"username"`
	Password   string `json:"password"`
	DeviceName string `json:"device_name"`
}

func HandleLogin(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	var req LoginReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid json payload structure"})
		return
	}

	svc := services.NewAuthService()
	user, tokens, err := svc.Login(r.Context(), req.Username, req.Password, req.DeviceName)
	if respondIfBusy(w, err) {
		return
	}
	// A right password for an account with two-step sign-in: no tokens yet.
	var needCode *services.TwoFactorRequiredError
	if errors.As(err, &needCode) {
		_ = json.NewEncoder(w).Encode(models.JSONResponse{
			Success: true,
			Data: map[string]interface{}{
				"two_factor_required": true,
				"challenge":           needCode.Challenge,
			},
		})
		return
	}
	if err != nil {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{
		Success: true,
		Data: map[string]interface{}{
			"user":   user,
			"tokens": tokens,
		},
	})
}

type RefreshReq struct {
	RefreshToken string `json:"refresh_token"`
	DeviceName   string `json:"device_name"`
}

func HandleRefresh(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")

	var req RefreshReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Invalid json payload structure"})
		return
	}

	if req.RefreshToken == "" {
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Refresh token parameter missing"})
		return
	}

	svc := services.NewAuthService()
	tokens, err := svc.Refresh(r.Context(), req.RefreshToken, req.DeviceName)
	if errors.Is(err, services.ErrRefreshInvalid) || errors.Is(err, services.ErrRefreshRevoked) {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: err.Error()})
		return
	}
	// The app signs out on a 401, so it is only for a token that is no good.
	if err != nil {
		log.Printf("refresh: %v", err)
		w.WriteHeader(http.StatusInternalServerError)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Couldn't refresh the session. Try again."})
		return
	}

	_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: true, Data: tokens})
}

func HandleOAuthRedirect(w http.ResponseWriter, r *http.Request) {
	provider := chi.URLParam(r, "provider")
	state := services.GenerateStateToken()

	cookie := &http.Cookie{
		Name:     "oauth_state",
		Value:    state,
		Path:     "/",
		HttpOnly: true,
		Secure:   false,
		SameSite: http.SameSiteLaxMode,
		MaxAge:   300,
	}
	http.SetCookie(w, cookie)
	http.SetCookie(w, appStateCookie(r.URL.Query().Get("app_state")))

	var urlStr string
	switch provider {
	case "google":
		urlStr = config.GoogleConfig.AuthCodeURL(state)
	case "github":
		urlStr = config.GithubConfig.AuthCodeURL(state)
	default:
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusBadRequest)
		_ = json.NewEncoder(w).Encode(models.JSONResponse{Success: false, Error: "Unsupported OAuth provider context"})
		return
	}

	http.Redirect(w, r, urlStr, http.StatusTemporaryRedirect)
}

const appStateCookieName = "oauth_app_state"

var appStatePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)

// appStateCookie keeps the app's one-time value while the person is at the
// provider. Without a usable value, any earlier one is removed.
func appStateCookie(value string) *http.Cookie {
	cookie := &http.Cookie{
		Name:     appStateCookieName,
		Path:     "/",
		HttpOnly: true,
		Secure:   false,
		SameSite: http.SameSiteLaxMode,
		MaxAge:   -1,
	}
	if appStatePattern.MatchString(value) {
		cookie.Value = value
		cookie.MaxAge = 300
	}
	return cookie
}

// handoffQuery is what the sign-in link carries back to the app: the tokens and,
// when the app sent one, its one-time value.
func handoffQuery(r *http.Request, accessToken, refreshToken string) string {
	query := url.Values{"access_token": {accessToken}, "refresh_token": {refreshToken}}
	if c, err := r.Cookie(appStateCookieName); err == nil && appStatePattern.MatchString(c.Value) {
		query.Set("app_state", c.Value)
	}
	return query.Encode()
}

func HandleOAuthCallback(w http.ResponseWriter, r *http.Request) {
	provider := chi.URLParam(r, "provider")
	code := r.URL.Query().Get("code")
	state := r.URL.Query().Get("state")

	cookie, err := r.Cookie("oauth_state")
	if err != nil || cookie.Value != state {
		renderHandoffError(w, "State token match validation failed.")
		return
	}

	profile, err := services.ProcessCallback(r.Context(), provider, code)
	if err != nil {
		renderHandoffError(w, fmt.Sprintf("OAuth processing error: %s", err.Error()))
		return
	}

	userRepo := repository.NewUserRepository()
	u, err := oauthAccount(r.Context(), userRepo, provider, profile)
	switch {
	case errors.Is(err, errOAuthUnverified):
		renderHandoffError(w, "Verify your email address with the provider, then sign in again.")
		return
	case errors.Is(err, services.ErrRegistrationClosed):
		renderHandoffError(w, "Registration is closed on this server.")
		return
	case err != nil:
		log.Printf("oauth: %v", err)
		renderHandoffError(w, "Failed to allocate user account credentials.")
		return
	}

	// The browser can't say what phone it is on; the app names the session on
	// its first refresh.
	tokens, err := services.NewAuthService().StartSession(r.Context(), u.ID, "")
	if err != nil {
		renderHandoffError(w, "Token generation failure.")
		return
	}

	query := handoffQuery(r, tokens.AccessToken, tokens.RefreshToken)
	customSchemeURL := "elephant://oauth-callback?" + query
	intentURL := "intent://oauth-callback?" + query +
		"#Intent;scheme=elephant;package=in.commandlinecoding.elephant;end;"

	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)

	htmlPage := fmt.Sprintf(`<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Elephant Authentication</title>
    <style>
        * { box-sizing: border-box; }
        body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            background-color: #0d1117;
            color: #c9d1d9;
            display: flex;
            align-items: center;
            justify-content: center;
            min-height: 100vh;
            margin: 0;
            padding: 20px;
        }
        .card {
            background: #161b22;
            border: 1px solid #30363d;
            border-radius: 16px;
            padding: 32px 24px;
            max-width: 400px;
            width: 100%%;
            text-align: center;
            box-shadow: 0 10px 25px rgba(0, 0, 0, 0.5);
        }
        .icon {
            font-size: 48px;
            margin-bottom: 16px;
        }
        h2 {
            margin: 0 0 8px 0;
            color: #58a6ff;
            font-size: 20px;
        }
        p {
            margin: 0 0 24px 0;
            font-size: 14px;
            color: #8b949e;
        }
        .btn {
            display: block;
            width: 100%%;
            background-color: #238636;
            color: #ffffff;
            text-decoration: none;
            font-weight: 600;
            font-size: 15px;
            padding: 12px 20px;
            border-radius: 8px;
            border: none;
            cursor: pointer;
            transition: background-color 0.2s;
        }
        .btn:hover { background-color: #2ea043; }
    </style>
</head>
<body>
    <div class="card">
        <div class="icon">🐘</div>
        <h2>Sign In Successful</h2>
        <p>Redirecting back to the Elephant application...</p>
        <a id="launch-btn" href="%s" class="btn">Open Elephant App</a>
    </div>
    <script>
        const intentUri = "%s";
        const customScheme = "%s";

        function triggerRedirect() {
            window.location.href = intentUri;

            setTimeout(function() {
                window.location.href = customScheme;
            }, 400);
        }

        document.getElementById('launch-btn').addEventListener('click', function(e) {
            triggerRedirect();
        });

        window.onload = function() {
            triggerRedirect();
        };
    </script>
</body>
</html>`, customSchemeURL, intentURL, customSchemeURL)

	_, _ = w.Write([]byte(htmlPage))
}

// errOAuthUnverified is a sign-in that needs an email address the provider
// hasn't verified.
var errOAuthUnverified = errors.New("no verified email address")

// oauthUsernameAttempts is how many usernames are tried for a new account.
const oauthUsernameAttempts = 5

// oauthAccount finds the account a provider sign-in belongs to, linking it by
// email or making a new one. Both of those need a verified address, or one
// person could take or claim another's.
func oauthAccount(ctx context.Context, userRepo *repository.UserRepository, provider string, profile *services.OAuthProfile) (*models.User, error) {
	u, err := userRepo.FindByProviderID(ctx, provider, profile.ID)
	if !errors.Is(err, pgx.ErrNoRows) {
		return u, err
	}
	if profile.Email == "" {
		return nil, errOAuthUnverified
	}
	u, err = userRepo.FindByEmail(ctx, profile.Email)
	if err == nil {
		return u, userRepo.LinkProviderAccount(ctx, u.ID, provider, profile.ID)
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return nil, err
	}
	if services.RegistrationClosed() {
		return nil, services.ErrRegistrationClosed
	}

	baseUsername := cleanAlphanumeric(strings.Split(profile.Email, "@")[0])
	for range oauthUsernameAttempts {
		username := fmt.Sprintf("%s.%s", baseUsername, generateRandom4Digits())
		exists, err := userRepo.UsernameExists(ctx, username)
		if err != nil {
			return nil, err
		}
		if !exists {
			return userRepo.CreateOAuthUser(ctx, username, profile.Email, profile.Name, provider, profile.ID)
		}
	}
	return nil, repository.ErrUsernameTaken
}

func renderHandoffError(w http.ResponseWriter, message string) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusUnauthorized)

	htmlError := fmt.Sprintf(`<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Authentication Error</title>
    <style>
        body {
            font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
            background-color: #0d1117;
            color: #f85149;
            display: flex;
            align-items: center;
            justify-content: center;
            min-height: 100vh;
            margin: 0;
            padding: 20px;
        }
        .card {
            background: #161b22;
            border: 1px solid #30363d;
            border-radius: 16px;
            padding: 32px 24px;
            max-width: 400px;
            width: 100%%;
            text-align: center;
        }
        h2 { margin-top: 0; }
        p { color: #8b949e; font-size: 14px; }
    </style>
</head>
<body>
    <div class="card">
        <h2>Authentication Failed</h2>
        <p>%s</p>
    </div>
</body>
</html>`, message)

	_, _ = w.Write([]byte(htmlError))
}

func cleanAlphanumeric(s string) string {
	reg := regexp.MustCompile("[^a-zA-Z0-9]")
	processed := reg.ReplaceAllString(s, "")
	if processed == "" {
		return "user"
	}
	return processed
}

func generateRandom4Digits() string {
	n, err := rand.Int(rand.Reader, big.NewInt(10000))
	if err != nil {
		return "1729"
	}
	return fmt.Sprintf("%04d", n.Int64())
}
