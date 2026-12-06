// commerce-oidc-client performs provider operations for the Commerce web edge.
// The caller owns browser state and invokes this command over private pipes.
package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strconv"
	"time"
	"unicode/utf8"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

const maxAuthAge = 300

var errRejected = errors.New("OIDC operation rejected")

type config struct {
	Issuer       string `json:"issuer"`
	ClientID     string `json:"client_id"`
	ClientSecret string `json:"client_secret"`
	RedirectURI  string `json:"redirect_uri"`
	// A loopback-only test instance can run without a public DNS name.
	AllowLoopbackHTTP bool `json:"allow_loopback_http"`
}

type request struct {
	Operation      string `json:"operation"`
	State          string `json:"state"`
	Nonce          string `json:"nonce"`
	Verifier       string `json:"verifier"`
	Code           string `json:"code"`
	Reauthenticate bool   `json:"reauthenticate"`
	EmailSignIn    bool   `json:"email_sign_in"`
}

type claims struct {
	Issuer        string `json:"iss"`
	Audience      string `json:"aud"`
	Subject       string `json:"sub"`
	AuthTime      int64  `json:"auth_time"`
	Expiry        int64  `json:"exp"`
	EmailVerified bool   `json:"email_verified,omitempty"`
}

func (c config) allows(rawURL string) bool {
	u, err := url.Parse(rawURL)
	if err != nil || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.Opaque != "" {
		return false
	}
	if u.Scheme == "https" {
		return true
	}
	ip := net.ParseIP(u.Hostname())
	return c.AllowLoopbackHTTP && u.Scheme == "http" && ip != nil && ip.IsLoopback()
}

type providerTransport struct {
	config config
	next   http.RoundTripper
}

func (t providerTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	if !t.config.allows(r.URL.String()) {
		return nil, errRejected
	}
	resp, err := t.next.RoundTrip(r)
	if err != nil {
		return nil, err
	}
	resp.Body = http.MaxBytesReader(nil, resp.Body, 1024*1024)
	return resp, nil
}

func run(c config, r request) (any, error) {
	if !c.allows(c.Issuer) || !c.allows(c.RedirectURI) ||
		c.ClientID == "" || c.ClientSecret == "" || len(r.Nonce) != 64 ||
		len(r.Verifier) != 64 {
		return nil, errRejected
	}
	if r.Operation != "begin" && r.Operation != "finish" {
		return nil, errRejected
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Timeout:   4 * time.Second,
		Transport: providerTransport{config: c, next: transport},
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ctx = oidc.ClientContext(ctx, client)
	p, err := oidc.NewProvider(ctx, c.Issuer)
	if err != nil {
		return nil, err
	}
	var metadata struct {
		JWKS        string   `json:"jwks_uri"`
		PKCE        []string `json:"code_challenge_methods_supported"`
		AuthMethods []string `json:"token_endpoint_auth_methods_supported"`
	}
	if err := p.Claims(&metadata); err != nil {
		return nil, err
	}
	endpoints := p.Endpoint()
	if !c.allows(endpoints.AuthURL) || !c.allows(endpoints.TokenURL) || !c.allows(metadata.JWKS) {
		return nil, errRejected
	}
	if !slices.Contains(metadata.PKCE, "S256") {
		return nil, errRejected
	}
	switch {
	case len(metadata.AuthMethods) == 0 || slices.Contains(metadata.AuthMethods, "client_secret_basic"):
		endpoints.AuthStyle = oauth2.AuthStyleInHeader
	case slices.Contains(metadata.AuthMethods, "client_secret_post"):
		endpoints.AuthStyle = oauth2.AuthStyleInParams
	default:
		return nil, errRejected
	}
	oauth := oauth2.Config{
		ClientID: c.ClientID, ClientSecret: c.ClientSecret,
		RedirectURL: c.RedirectURI, Endpoint: endpoints, Scopes: []string{oidc.ScopeOpenID},
	}
	if r.EmailSignIn {
		oauth.Scopes = append(oauth.Scopes, "email")
	}
	if r.Operation == "begin" {
		if len(r.State) != 64 {
			return nil, errRejected
		}
		options := []oauth2.AuthCodeOption{
			oauth2.S256ChallengeOption(r.Verifier), oidc.Nonce(r.Nonce),
			oauth2.SetAuthURLParam("max_age", strconv.Itoa(maxAuthAge)),
		}
		if r.Reauthenticate {
			options = append(options, oauth2.SetAuthURLParam("prompt", "login"))
		}
		return map[string]string{"authorization_url": oauth.AuthCodeURL(r.State, options...)}, nil
	}
	if len(r.Code) == 0 || len(r.Code) > 4096 {
		return nil, errRejected
	}
	token, err := oauth.Exchange(ctx, r.Code, oauth2.VerifierOption(r.Verifier))
	if err != nil {
		return nil, err
	}
	raw, ok := token.Extra("id_token").(string)
	if !ok || len(raw) > 65536 {
		return nil, errRejected
	}
	id, err := p.VerifierContext(ctx, &oidc.Config{
		ClientID: c.ClientID, SupportedSigningAlgs: []string{oidc.RS256},
	}).Verify(ctx, raw)
	if err != nil {
		return nil, err
	}
	if id.AccessTokenHash != "" && id.VerifyAccessToken(token.AccessToken) != nil {
		return nil, errRejected
	}
	return verifiedClaims(id, c.ClientID, r.Nonce, time.Now().Unix())
}

func verifiedClaims(id *oidc.IDToken, client, nonce string, now int64) (claims, error) {
	var fields struct {
		AuthTime      int64  `json:"auth_time"`
		AZP           string `json:"azp"`
		Email         string `json:"email"`
		EmailVerified bool   `json:"email_verified"`
	}
	if err := id.Claims(&fields); err != nil {
		return claims{}, err
	}
	if subtle.ConstantTimeCompare([]byte(id.Nonce), []byte(nonce)) != 1 ||
		len(id.Audience) != 1 || id.Audience[0] != client ||
		(fields.AZP != "" && fields.AZP != client) ||
		id.Subject == "" || !utf8.ValidString(id.Subject) || len(id.Subject) > 255 ||
		id.Expiry.Unix() <= now || id.IssuedAt.Unix() <= 0 || id.IssuedAt.Unix() > now ||
		fields.AuthTime <= 0 || fields.AuthTime > now ||
		now-fields.AuthTime > maxAuthAge {
		return claims{}, errRejected
	}
	return claims{id.Issuer, client, id.Subject, fields.AuthTime, id.Expiry.Unix(), fields.EmailVerified && fields.Email != ""}, nil
}

func readJSON(in io.Reader, dest any) error {
	decoder := json.NewDecoder(io.LimitReader(in, 16384))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(dest); err != nil {
		return err
	}
	var extra any
	if err := decoder.Decode(&extra); err != io.EOF {
		return errRejected
	}
	return nil
}

func main() {
	if len(os.Args) != 2 {
		os.Exit(1)
	}
	file, err := os.Open(os.Args[1])
	if err != nil {
		os.Exit(1)
	}
	defer file.Close()
	var c config
	var r request
	if readJSON(file, &c) != nil || readJSON(os.Stdin, &r) != nil {
		os.Exit(1)
	}
	result, err := run(c, r)
	if err != nil {
		// Provider errors can contain codes, token responses, and PII.
		os.Exit(1)
	}
	output, err := json.Marshal(result)
	if err != nil || len(output) > 4096 {
		os.Exit(1)
	}
	if _, err := os.Stdout.Write(output); err != nil {
		os.Exit(1)
	}
}
