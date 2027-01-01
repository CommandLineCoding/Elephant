package controllers

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

func TestSignInLinkCarriesTheAppsValueBack(t *testing.T) {
	value := "abcdefghijklmnop_-123"
	r := httptest.NewRequest(http.MethodGet, "/", nil)
	r.AddCookie(appStateCookie(value))

	got, err := url.ParseQuery(handoffQuery(r, "a", "r"))
	if err != nil {
		t.Fatal(err)
	}
	if got.Get("app_state") != value || got.Get("access_token") != "a" || got.Get("refresh_token") != "r" {
		t.Fatalf("unexpected query: %v", got)
	}
}

func TestSignInLinkLeavesOutAMissingOrOddValue(t *testing.T) {
	for _, value := range []string{"", "short", "has spaces in it here", "abc&access_token=x123456"} {
		if c := appStateCookie(value); c.Value != "" || c.MaxAge >= 0 {
			t.Errorf("%q was kept", value)
		}
	}
	r := httptest.NewRequest(http.MethodGet, "/", nil)
	got, _ := url.ParseQuery(handoffQuery(r, "a", "r"))
	if got.Has("app_state") {
		t.Fatalf("unexpected query: %v", got)
	}
}
