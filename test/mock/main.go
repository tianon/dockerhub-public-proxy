// Mock Docker Hub registry + token service + admin endpoint, for testing dockerhub-public-proxy implementations.
package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

type reqLog struct {
	Method string `json:"method"`
	Path   string `json:"path"`
	Accept string `json:"accept"`
	Auth   string `json:"auth"`
	UA     string `json:"ua"`
	Host   string `json:"host"`
	Cookie string `json:"cookie"`
}

var (
	mu        sync.Mutex
	tokens    = map[string]tokInfo{}
	manifests = map[string][]byte{} // digest -> body
	regLog    []reqLog
	tokLog    []reqLog
	authDelay time.Duration
	ttl       = 300 * time.Second
	authAddr  string
)

type tokInfo struct {
	repo    string
	expires time.Time
}

var scopeRE = regexp.MustCompile(`^repository:([^:]+):pull$`)
var tagRE = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)

func entry(r *http.Request) reqLog {
	return reqLog{r.Method, r.URL.RequestURI(), r.Header.Get("Accept"), r.Header.Get("Authorization"), r.Header.Get("User-Agent"), r.Host, r.Header.Get("Cookie")}
}

func newToken(repo string) string {
	b := make([]byte, 16)
	rand.Read(b)
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT","kid":"MOCK"}`))
	pl := base64.RawURLEncoding.EncodeToString([]byte(fmt.Sprintf(`{"access":[{"type":"repository","name":%q,"actions":["pull"]}],"jti":%x,"pad":%q}`, repo, b, strings.Repeat("x", 900))))
	sig := base64.RawURLEncoding.EncodeToString([]byte(strings.Repeat("S", 256)))
	return hdr + "." + pl + "." + sig
}

func registry(w http.ResponseWriter, r *http.Request) {
	mu.Lock()
	regLog = append(regLog, entry(r))
	mu.Unlock()

	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v2/"), "/")
	if len(parts) < 4 || (parts[2] != "manifests" && parts[2] != "blobs") {
		http.NotFound(w, r)
		return
	}
	repo := parts[0] + "/" + parts[1]
	kind, ref := parts[2], strings.Join(parts[3:], "/")

	// auth
	authed := false
	hadBearer := false
	if a := r.Header.Get("Authorization"); strings.HasPrefix(a, "Bearer ") {
		hadBearer = true
		mu.Lock()
		ti, ok := tokens[strings.TrimPrefix(a, "Bearer ")]
		mu.Unlock()
		authed = ok && ti.repo == repo && time.Now().Before(ti.expires)
	}
	if !authed {
		wa := fmt.Sprintf(`Bearer realm="http://%s/token",service="registry.docker.io",scope="repository:%s:pull"`, authAddr, repo)
		if hadBearer {
			wa += `,error="invalid_token"`
		}
		w.Header().Set("WWW-Authenticate", wa)
		w.Header().Set("Content-Type", "application/json")
		body := `{"errors":[{"code":"UNAUTHORIZED","message":"authentication required","detail":[{"Type":"repository","Class":"","Name":"` + repo + `","Action":"pull"}]}]}` + "\n"
		w.Header().Set("Content-Length", strconv.Itoa(len(body)))
		w.WriteHeader(401)
		if r.Method != "HEAD" {
			w.Write([]byte(body))
		}
		return
	}

	if repo == "ratelimit/test" {
		body := `{"errors":[{"code":"TOOMANYREQUESTS","message":"You have reached your pull rate limit."}]}` + "\n"
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Retry-After", "60")
		w.Header().Set("Content-Length", strconv.Itoa(len(body)))
		w.WriteHeader(429)
		if r.Method != "HEAD" {
			w.Write([]byte(body))
		}
		return
	}

	if kind == "blobs" {
		w.Header().Set("Location", "http://cdn.invalid/"+repo+"/"+ref+"?sig=abc")
		w.Header().Set("Content-Length", "0")
		w.WriteHeader(307)
		return
	}

	var body []byte
	if strings.HasPrefix(ref, "sha256:") {
		mu.Lock()
		body = manifests[ref]
		mu.Unlock()
	} else if ref != "missing" && tagRE.MatchString(ref) {
		body = []byte(fmt.Sprintf(`{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[],"annotations":{"repo":%q,"tag":%q}}`, repo, ref) + "\n")
		sum := sha256.Sum256(body)
		mu.Lock()
		manifests[fmt.Sprintf("sha256:%x", sum)] = body
		mu.Unlock()
	}
	if body == nil {
		eb := `{"errors":[{"code":"MANIFEST_UNKNOWN","message":"manifest unknown"}]}` + "\n"
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Length", strconv.Itoa(len(eb)))
		w.WriteHeader(404)
		if r.Method != "HEAD" {
			w.Write([]byte(eb))
		}
		return
	}
	sum := sha256.Sum256(body)
	w.Header().Set("Content-Type", "application/vnd.oci.image.index.v1+json")
	w.Header().Set("Docker-Content-Digest", fmt.Sprintf("sha256:%x", sum))
	w.Header().Set("Etag", fmt.Sprintf(`"sha256:%x"`, sum))
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(200)
	if r.Method != "HEAD" {
		w.Write(body)
	}
}

func auth(w http.ResponseWriter, r *http.Request) {
	mu.Lock()
	tokLog = append(tokLog, entry(r))
	d := authDelay
	t := ttl
	mu.Unlock()
	time.Sleep(d)
	m := scopeRE.FindStringSubmatch(r.URL.Query().Get("scope"))
	if m == nil || r.URL.Query().Get("service") != "registry.docker.io" {
		w.WriteHeader(400)
		w.Write([]byte(`{"details":"invalid scope or service"}`))
		return
	}
	tok := newToken(m[1])
	mu.Lock()
	tokens[tok] = tokInfo{m[1], time.Now().Add(t)}
	mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"token": tok, "access_token": tok, "expires_in": int(t.Seconds()), "issued_at": time.Now().UTC().Format(time.RFC3339)})
}

func admin(w http.ResponseWriter, r *http.Request) {
	mu.Lock()
	defer mu.Unlock()
	switch r.URL.Path {
	case "/stats":
		json.NewEncoder(w).Encode(map[string]any{"registry": regLog, "token": tokLog})
	case "/reset":
		regLog, tokLog = nil, nil
	case "/expire":
		tokens = map[string]tokInfo{}
	case "/delay":
		ms, _ := strconv.Atoi(r.URL.Query().Get("ms"))
		authDelay = time.Duration(ms) * time.Millisecond
	case "/ttl":
		s, _ := strconv.Atoi(r.URL.Query().Get("s"))
		ttl = time.Duration(s) * time.Second
	default:
		http.NotFound(w, r)
	}
}

func main() {
	reg := flag.String("registry", "127.0.0.1:19001", "")
	au := flag.String("auth", "127.0.0.1:19002", "")
	ad := flag.String("admin", "127.0.0.1:19003", "")
	flag.Parse()
	authAddr = *au
	go func() { log.Fatal(http.ListenAndServe(*reg, http.HandlerFunc(registry))) }()
	go func() { log.Fatal(http.ListenAndServe(*au, http.HandlerFunc(auth))) }()
	log.Fatal(http.ListenAndServe(*ad, http.HandlerFunc(admin)))
}
