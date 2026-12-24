// A disposable, authenticated OCI Distribution endpoint for the native Docker CLI test.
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
	"strconv"
	"strings"
	"time"

	"github.com/google/go-containerregistry/pkg/registry"
)

func main() {
	password := os.Getenv("DOCKAIR_FIXTURE_PASSWORD")
	if len(os.Args) != 4 || password == "" || (os.Args[3] != "basic" && os.Args[3] != "bearer" && os.Args[3] != "tokens") {
		log.Fatal("missing fixture TLS certificate, key, password or challenge mode")
	}
	port := "0"
	guestHTTPPort, guestHTTP := os.LookupEnv("DOCKAIR_FIXTURE_HTTP_PORT")
	if guestHTTP {
		number, err := strconv.ParseUint(guestHTTPPort, 10, 16)
		if os.Args[3] != "basic" || err != nil || number == 0 {
			log.Fatal("guest HTTP requires basic mode and a loopback port from 1 to 65535")
		}
		port = strconv.FormatUint(number, 10)
	}
	host := "127.0.0.1"
	if address, ok := os.LookupEnv("DOCKAIR_FIXTURE_PRIVATE_TLS_IP"); ok {
		ip := net.ParseIP(address)
		if guestHTTP || ip.To4() == nil || !ip.IsPrivate() {
			log.Fatal("inter-worker registry requires TLS and a private IPv4 address")
		}
		host = ip.String()
	}
	listener, err := net.Listen("tcp4", net.JoinHostPort(host, port))
	if err != nil {
		log.Fatal(err)
	}
	requests, err := os.OpenFile(os.Getenv("DOCKAIR_FIXTURE_REQUESTS"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		log.Fatal(err)
	}
	manifests, err := os.OpenFile(requests.Name()+".manifests", os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		log.Fatal(err)
	}
	images := registry.New(registry.Logger(log.New(io.Discard, "", 0)))
	var reads *os.File
	if path := os.Getenv("DOCKAIR_FIXTURE_READ_LOG"); path != "" {
		reads, err = os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
		if err != nil {
			log.Fatal(err)
		}
		defer reads.Close()
	}
	// Record only resource paths and authentication results, never headers or tokens.
	record := func(r *http.Request, authorized bool) {
		if reads == nil || (r.Method != http.MethodGet && r.Method != http.MethodHead) {
			return
		}
		if _, err := fmt.Fprintf(reads, "%s %t %s\n", r.Method, authorized, r.URL.Path); err != nil {
			log.Fatal(err)
		}
	}
	repo := os.Getenv("DOCKAIR_FIXTURE_REPOSITORY")
	if os.Args[3] == "tokens" {
		serveEngineTokens(listener, images, password, repo, requests.Name(), record)
		return
	}
	scope := func(repo string) string { return "repository:" + repo + ":pull,push" }
	token := func(scope string) string {
		mac := hmac.New(sha256.New, []byte(password))
		mac.Write([]byte(scope))
		return hex.EncodeToString(mac.Sum(nil))
	}
	server := &http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, err := requests.Write([]byte{1}); err != nil {
			log.Fatal(err)
		}
		user, secret, ok := r.BasicAuth()
		authorized := ok && user == "fixture" && secret == password
		challenge := `Basic realm="dockair-fixture"`
		if os.Args[3] == "bearer" {
			if r.URL.Path == "/token" {
				query := r.URL.Query()
				requested := query.Get("scope")
				if !authorized || query.Get("service") != "dockair-fixture" || (requested != "" && requested != scope(repo) && requested != scope(repo+"-partial")) {
					http.Error(w, "invalid token request", http.StatusUnauthorized)
					return
				}
				w.Header().Set("Content-Type", "application/json")
				json.NewEncoder(w).Encode(map[string]string{"token": token(query.Get("scope"))})
				return
			}
			required := ""
			challenge = fmt.Sprintf(`Bearer realm="https://%s/token",service="dockair-fixture"`, listener.Addr())
			if strings.TrimRight(r.URL.Path, "/") != "/v2" {
				required = scope(repo)
				if strings.HasPrefix(r.URL.Path, "/v2/"+repo+"-partial/") {
					required = scope(repo + "-partial")
				}
				challenge += fmt.Sprintf(`,scope="%s"`, required)
			}
			authorized = r.Header.Get("Authorization") == "Bearer "+token(required)
		}
		record(r, authorized)
		if !authorized {
			w.Header().Set("WWW-Authenticate", challenge)
			http.Error(w, "authentication required", http.StatusUnauthorized)
			return
		}
		if r.Method == http.MethodPut && strings.Contains(r.URL.Path, "/manifests/") {
			if _, err := fmt.Fprintln(manifests, r.URL.Path); err != nil {
				log.Fatal(err)
			}
		}
		images.ServeHTTP(w, r)
	})}
	fmt.Println(listener.Addr())
	if guestHTTP {
		log.Fatal(server.Serve(listener))
	}
	log.Fatal(server.ServeTLS(listener, os.Args[1], os.Args[2]))
}
