package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

// The independent client seeds the registry using a different secret from either Docker token.
// Receipts contain only event names and the repository scope, never credentials or form bodies.
func serveEngineTokens(
	listener net.Listener, images http.Handler, controlSecret, repo, receiptPath string, record func(*http.Request, bool),
) {
	refresh, preissued := os.Getenv("DOCKAIR_FIXTURE_REFRESH"), os.Getenv("DOCKAIR_FIXTURE_ACCESS")
	if refresh == "" || preissued == "" {
		log.Fatal("token fixture needs both generated token values")
	}
	events, err := os.OpenFile(receiptPath+".tokens", os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		log.Fatal(err)
	}
	receipt := func(event string) {
		if _, err := fmt.Fprintln(events, event); err != nil {
			log.Fatal(err)
		}
	}
	token := func(scope string) string {
		mac := hmac.New(sha256.New, []byte(controlSecret))
		mac.Write([]byte("access:" + scope))
		return hex.EncodeToString(mac.Sum(nil))
	}
	sink, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}
	sinkServer := &http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 65537))
		receipt("other-origin-request")
		if r.Header.Get("Authorization") != "" || strings.Contains(string(body), refresh) || strings.Contains(r.URL.RawQuery, refresh) {
			receipt("other-origin-credential")
		}
		http.Error(w, "foreign origin", http.StatusForbidden)
	})}
	go func() { log.Fatal(sinkServer.ServeTLS(sink, os.Args[1], os.Args[2])) }()
	foreign := "https://" + sink.Addr().String() + "/token"
	server := &http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if user, secret, ok := r.BasicAuth(); ok && user == "fixture-control" && secret == controlSecret {
			images.ServeHTTP(w, r)
			return
		}
		mode, _ := os.ReadFile(receiptPath + ".mode")
		if r.URL.Path == "/token" {
			r.Body = http.MaxBytesReader(w, r.Body, 65536)
			if r.Method != http.MethodPost || r.ParseForm() != nil || r.PostForm.Get("grant_type") != "refresh_token" ||
				r.PostForm.Get("refresh_token") != refresh || r.PostForm.Get("service") != "dockair-fixture" ||
				r.PostForm.Get("client_id") == "" {
				http.Error(w, "refresh rejected", http.StatusUnauthorized)
				return
			}
			scope := r.PostForm.Get("scope")
			if scope != "" && scope != "repository:"+repo+":pull" && scope != "repository:"+repo+":pull,push" {
				http.Error(w, "scope rejected", http.StatusForbidden)
				return
			}
			receipt("refresh " + scope)
			if string(mode) == "redirect" {
				http.Redirect(w, r, foreign, http.StatusTemporaryRedirect)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]string{"access_token": token(scope), "token_type": "Bearer"})
			return
		}
		scope := ""
		if strings.TrimRight(r.URL.Path, "/") != "/v2" {
			scope = "repository:" + repo + ":pull"
			if r.Method != http.MethodHead && r.Method != http.MethodGet {
				scope += ",push"
			}
		}
		auth := r.Header.Get("Authorization")
		if strings.Contains(auth, refresh) || strings.Contains(r.URL.RawQuery, refresh) {
			receipt("refresh-at-registry")
		}
		authorized := auth == "Bearer "+preissued || auth == "Bearer "+token(scope)
		if scope == "" || scope == "repository:"+repo+":pull" {
			authorized = authorized || auth == "Bearer "+token("repository:"+repo+":pull,push")
		}
		if scope == "" {
			authorized = authorized || auth == "Bearer "+token("repository:"+repo+":pull")
		}
		record(r, authorized)
		if authorized {
			images.ServeHTTP(w, r)
			return
		}
		realm := "https://" + listener.Addr().String() + "/token"
		if string(mode) == "other-origin" {
			realm = foreign
		}
		challenge := fmt.Sprintf(`Bearer realm="%s",service="dockair-fixture"`, realm)
		if scope != "" {
			challenge += fmt.Sprintf(`,scope="%s"`, scope)
		}
		w.Header().Set("WWW-Authenticate", challenge)
		http.Error(w, "authentication required", http.StatusUnauthorized)
	})}
	fmt.Println(listener.Addr())
	log.Fatal(server.ServeTLS(listener, os.Args[1], os.Args[2]))
}
