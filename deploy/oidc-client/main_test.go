package main

import (
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	jose "github.com/go-jose/go-jose/v4"
	"golang.org/x/oauth2"
)

func TestAuthorizationCodeFlow(t *testing.T) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, nil)
	if err != nil {
		t.Fatal(err)
	}
	proof := request{Operation: "begin", State: strings.Repeat("a", 64),
		Nonce: strings.Repeat("b", 64), Verifier: strings.Repeat("c", 64), Reauthenticate: true}
	cfg := config{ClientID: "customer", ClientSecret: "test-secret", AllowLoopbackHTTP: true}
	mux := http.NewServeMux()
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	cfg.Issuer = server.URL
	cfg.RedirectURI = server.URL + "/customer/callback"

	mux.HandleFunc("/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{
			"issuer": cfg.Issuer, "authorization_endpoint": server.URL + "/authorize",
			"token_endpoint": server.URL + "/token", "jwks_uri": server.URL + "/jwks",
			"id_token_signing_alg_values_supported": []string{"RS256"},
			"code_challenge_methods_supported":      []string{"S256"},
			"token_endpoint_auth_methods_supported": []string{"client_secret_post"},
		})
	})
	mux.HandleFunc("/jwks", func(w http.ResponseWriter, _ *http.Request) {
		json.NewEncoder(w).Encode(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{
			{Key: &key.PublicKey, Algorithm: "RS256", Use: "sig"},
		}})
	})
	now := time.Now().Unix()
	mux.HandleFunc("/token", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.FormValue("code_verifier") != proof.Verifier ||
			r.FormValue("redirect_uri") != cfg.RedirectURI ||
			r.FormValue("client_secret") != cfg.ClientSecret ||
			r.FormValue("grant_type") != "authorization_code" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		fields := map[string]any{"iss": cfg.Issuer, "aud": cfg.ClientID, "sub": "opaque-subject",
			"nonce": proof.Nonce, "iat": now, "auth_time": now, "exp": now + 600}
		switch r.FormValue("code") {
		case "valid", "invalid-signature":
		case "verified-email":
			fields["email"] = "fixture@example.test"
			fields["email_verified"] = true
		case "unverified-email":
			fields["email"] = "fixture@example.test"
			fields["email_verified"] = false
		case "missing-email":
			fields["email_verified"] = true
		case "wrong-nonce":
			fields["nonce"] = "other"
		case "wrong-issuer":
			fields["iss"] = "https://other.invalid"
		case "wrong-audience":
			fields["aud"] = []string{cfg.ClientID, "other-client"}
		case "wrong-authorized-party":
			fields["azp"] = "other-client"
		case "missing-subject":
			delete(fields, "sub")
		case "missing-auth-time":
			delete(fields, "auth_time")
		case "old-auth-time":
			fields["auth_time"] = now - 301
		case "future-auth-time":
			fields["auth_time"] = now + 120
		case "expired":
			fields["exp"] = now - 1
		default:
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		payload, _ := json.Marshal(fields)
		signed, signErr := signer.Sign(payload)
		if signErr != nil {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		jwt, _ := signed.CompactSerialize()
		if r.FormValue("code") == "invalid-signature" {
			parts := strings.Split(jwt, ".")
			parts[2] = strings.Repeat("A", len(parts[2]))
			jwt = strings.Join(parts, ".")
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"access_token": "test-access", "id_token": jwt})
	})

	result, err := run(cfg, proof)
	if err != nil {
		t.Fatal(err)
	}
	auth, err := url.Parse(result.(map[string]string)["authorization_url"])
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"state": proof.State, "nonce": proof.Nonce, "code_challenge_method": "S256",
		"code_challenge": oauth2.S256ChallengeFromVerifier(proof.Verifier), "max_age": "300",
		"redirect_uri": cfg.RedirectURI, "response_type": "code", "scope": "openid", "prompt": "login",
	}
	for name, value := range want {
		if auth.Query().Get(name) != value {
			t.Errorf("unexpected %s", name)
		}
	}
	if auth.Query().Has("client_secret") || auth.Query().Has("code_verifier") {
		t.Fatal("server-side proof sent to the browser")
	}
	for _, code := range []string{"valid", "invalid-signature", "wrong-nonce", "wrong-issuer",
		"wrong-audience", "wrong-authorized-party", "missing-subject", "missing-auth-time",
		"old-auth-time", "future-auth-time", "expired"} {
		t.Run(code, func(t *testing.T) {
			finish := request{Operation: "finish", Nonce: proof.Nonce, Verifier: proof.Verifier, Code: code}
			got, err := run(cfg, finish)
			if code == "valid" {
				if err != nil || got != (claims{cfg.Issuer, cfg.ClientID, "opaque-subject", now, now + 600, false}) {
					t.Fatalf("valid token rejected: %v", err)
				}
			} else if err == nil {
				t.Fatal("invalid token accepted")
			}
		})
	}
	proof.EmailSignIn = true
	result, err = run(cfg, proof)
	if err != nil {
		t.Fatal(err)
	}
	auth, err = url.Parse(result.(map[string]string)["authorization_url"])
	if err != nil || auth.Query().Get("scope") != "openid email" {
		t.Fatal("email sign-in must request the email scope")
	}
	for _, code := range []string{"verified-email", "unverified-email", "missing-email"} {
		t.Run(code, func(t *testing.T) {
			finish := request{Operation: "finish", Nonce: proof.Nonce, Verifier: proof.Verifier, Code: code, EmailSignIn: true}
			got, err := run(cfg, finish)
			if err != nil {
				t.Fatal(err)
			}
			if got.(claims).EmailVerified != (code == "verified-email") {
				t.Fatal("email verification requires a signed true claim and an email")
			}
			raw, err := json.Marshal(got)
			if err != nil || strings.Contains(string(raw), "@example.test") {
				t.Fatal("email address left the OIDC helper")
			}
		})
	}
	cfg.AllowLoopbackHTTP = false
	if _, err := run(cfg, proof); err == nil {
		t.Fatal("HTTP provider accepted without the test override")
	}
}
