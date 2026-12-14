package server

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/huangyingting/relaychat/services/relaychatd/internal/db"
	"github.com/huangyingting/relaychat/services/relaychatd/internal/nostrauth"
)

const (
	MaxJSONBodyBytes       = 64 * 1024
	MaxDiagnosticsBytes    = 16 * 1024
	MaxBlossomBlobBytes    = 64 * 1024 * 1024
	AccessTokenTTL         = 900 * time.Second
	RefreshTokenTTL        = 7 * 24 * time.Hour
	ChallengeTTL           = 5 * time.Minute
	sqlTimeLayout          = "2006-01-02T15:04:05.000000000Z"
	maxActiveChallenges    = 32
	maxDevicesPerUser      = 32
	maxFamiliesPerDevice   = 16
	maxActiveCallsPerOwner = 16
	maxUpstreamBodyBytes   = 64 * 1024
)

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			return true
		}
	}
	return false
}

func validateOutboundURL(raw string, allowWS bool) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	if len(trimmed) > 512 || hasControlChars(trimmed) {
		return errors.New("invalid configured endpoint URL")
	}
	u, err := url.Parse(trimmed)
	if err != nil || u.Host == "" || u.User != nil || u.Fragment != "" {
		return errors.New("invalid configured endpoint URL")
	}
	switch strings.ToLower(u.Scheme) {
	case "http", "https":
		return nil
	case "ws", "wss":
		if allowWS {
			return nil
		}
	}
	return errors.New("unsupported configured endpoint URL scheme")
}

func validateRelayURL(raw string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > 512 || hasControlChars(trimmed) {
		return errors.New("invalid bootstrap relay URL")
	}
	u, err := url.Parse(trimmed)
	if err != nil || u.Host == "" || u.User != nil || u.Fragment != "" {
		return errors.New("invalid bootstrap relay URL")
	}
	switch strings.ToLower(u.Scheme) {
	case "ws", "wss":
		return nil
	default:
		return errors.New("bootstrap relay URL must use ws or wss scheme")
	}
}

func isBase64URLToken(s string, minLen, maxLen int) bool {
	if len(s) < minLen || len(s) > maxLen {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_') {
			return false
		}
	}
	return true
}

func sanitizeRequestHost(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > 255 || hasControlChars(trimmed) {
		return "localhost"
	}
	if strings.ContainsAny(trimmed, " \t/@\\?#") {
		return "localhost"
	}
	if h, p, err := net.SplitHostPort(trimmed); err == nil {
		if h == "" || p == "" {
			return "localhost"
		}
		return trimmed
	}
	if strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]") {
		if net.ParseIP(trimmed[1:len(trimmed)-1]) != nil {
			return trimmed
		}
		return "localhost"
	}
	if strings.Contains(trimmed, ":") {
		return "localhost"
	}
	return trimmed
}

func validConsentedAt(raw string, now time.Time) bool {
	t, err := time.Parse(time.RFC3339, strings.TrimSpace(raw))
	if err != nil {
		return false
	}
	return t.Year() >= 2020 && !t.After(now.Add(10*time.Minute))
}

func formatSQLTime(t time.Time) string {
	return t.UTC().Format(sqlTimeLayout)
}

var (
	reHex64     = regexp.MustCompile(`^[0-9a-f]{64}$`)
	reETag      = regexp.MustCompile(`^"([1-9][0-9]*)"$`)
	reCap43     = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
	reAPNsToken = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	reFCMToken  = regexp.MustCompile(`^[A-Za-z0-9_:.-]+$`)
)

func isValidPushToken(provider, token string) bool {
	if len(token) < 16 || len(token) > 4096 || strings.Contains(token, "..") {
		return false
	}
	switch provider {
	case "apns":
		return reAPNsToken.MatchString(token)
	case "fcm":
		return reFCMToken.MatchString(token)
	default:
		return false
	}
}

type Config struct {
	PublicBaseURL             string
	SFUURL                    string
	LiveKitAPIURL             string
	LiveKitAPIKey             string
	LiveKitSecret             string
	FCMEndpoint               string
	FCMBearerToken            string
	APNsEndpoint              string
	APNsAuthToken             string
	APNsTopic                 string
	HTTPClient                *http.Client
	AtRestMasterKey           [32]byte
	BlobDir                   string
	BootstrapRelays           []string
	NowFunc                   func() time.Time
	RateLimitRPS              float64
	RateLimitBurst            int
	TrustForwardedHeaders     bool
	RequireAuthForBlossomList bool
	NIP05Directory            map[string]string
	AndroidPackageCertSHA256  string
	AppleAppID                string
}

const maxIPBuckets = 8192

type ipBucket struct {
	tokens   float64
	lastSeen time.Time
}

type Server struct {
	store      *db.Store
	cfg        Config
	httpClient *http.Client
	mux        *http.ServeMux
	rlMu       sync.Mutex
	rlBuckets  map[string]*ipBucket
	blobMu     sync.Mutex
}

func New(store *db.Store, cfg Config) (*Server, error) {
	if cfg.BlobDir == "" {
		return nil, errors.New("BlobDir required")
	}
	if err := os.MkdirAll(cfg.BlobDir, 0o700); err != nil {
		return nil, err
	}
	if cfg.SFUURL == "" {
		cfg.SFUURL = "wss://sfu.relaychat.example"
	}
	if err := validateOutboundURL(cfg.PublicBaseURL, false); err != nil {
		return nil, fmt.Errorf("PublicBaseURL: %w", err)
	}
	if err := validateOutboundURL(cfg.SFUURL, true); err != nil {
		return nil, fmt.Errorf("SFUURL: %w", err)
	}
	if err := validateOutboundURL(cfg.LiveKitAPIURL, false); err != nil {
		return nil, fmt.Errorf("LiveKitAPIURL: %w", err)
	}
	if err := validateOutboundURL(cfg.FCMEndpoint, false); err != nil {
		return nil, fmt.Errorf("FCMEndpoint: %w", err)
	}
	if err := validateOutboundURL(cfg.APNsEndpoint, false); err != nil {
		return nil, fmt.Errorf("APNsEndpoint: %w", err)
	}
	for name, val := range map[string]string{
		"LiveKitAPIKey":  cfg.LiveKitAPIKey,
		"LiveKitSecret":  cfg.LiveKitSecret,
		"FCMBearerToken": cfg.FCMBearerToken,
		"APNsAuthToken":  cfg.APNsAuthToken,
		"APNsTopic":      cfg.APNsTopic,
	} {
		if hasControlChars(val) || len(val) > 4096 {
			return nil, fmt.Errorf("%s contains invalid characters or length", name)
		}
	}
	if cfg.LiveKitAPIKey == "" {
		cfg.LiveKitAPIKey = "relaychat-livekit"
	}
	if cfg.LiveKitSecret == "" {
		var rnd [32]byte
		if _, err := rand.Read(rnd[:]); err != nil {
			return nil, fmt.Errorf("generate LiveKitSecret: %w", err)
		}
		cfg.LiveKitSecret = hex.EncodeToString(rnd[:])
		clear(rnd[:])
	}
	var zero [32]byte
	if cfg.AtRestMasterKey == zero {
		if _, err := rand.Read(cfg.AtRestMasterKey[:]); err != nil {
			return nil, fmt.Errorf("generate AtRestMasterKey: %w", err)
		}
	}
	if cfg.NowFunc == nil {
		cfg.NowFunc = func() time.Time { return time.Now().UTC() }
	}
	if len(cfg.BootstrapRelays) == 0 {
		cfg.BootstrapRelays = []string{"wss://relay.damus.io", "wss://nos.lol"}
	}
	cleanRelays := make([]string, 0, len(cfg.BootstrapRelays))
	for _, r := range cfg.BootstrapRelays {
		if err := validateRelayURL(r); err != nil {
			return nil, fmt.Errorf("BootstrapRelays: %w", err)
		}
		cleanRelays = append(cleanRelays, strings.TrimSpace(r))
	}
	cfg.BootstrapRelays = cleanRelays
	if cfg.RateLimitRPS == 0 {
		cfg.RateLimitRPS = 200
	}
	if cfg.RateLimitBurst == 0 {
		cfg.RateLimitBurst = 400
	}
	hc := cfg.HTTPClient
	if hc == nil {
		hc = &http.Client{
			Timeout: 5 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}

	s := &Server{
		store:      store,
		cfg:        cfg,
		httpClient: hc,
		mux:        http.NewServeMux(),
		rlBuckets:  make(map[string]*ipBucket),
	}
	s.registerRoutes()
	return s, nil
}

func (s *Server) clientIPFromRequest(r *http.Request) string {
	if s.cfg.TrustForwardedHeaders {
		if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
			first := strings.TrimSpace(strings.Split(xff, ",")[0])
			if h, _, err := net.SplitHostPort(first); err == nil {
				first = h
			}
			if ip := net.ParseIP(first); ip != nil {
				return ip.String()
			}
		}
	}
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err == nil && host != "" {
		if ip := net.ParseIP(host); ip != nil {
			return ip.String()
		}
		return host
	}
	if ip := net.ParseIP(strings.TrimSpace(r.RemoteAddr)); ip != nil {
		return ip.String()
	}
	if r.RemoteAddr != "" && len(r.RemoteAddr) <= 128 {
		return r.RemoteAddr
	}
	return "unknown"
}

func (s *Server) allowRequest(ip string, now time.Time) bool {
	if s.cfg.RateLimitRPS < 0 || s.cfg.RateLimitBurst < 0 {
		return true
	}
	s.rlMu.Lock()
	defer s.rlMu.Unlock()
	if _, exists := s.rlBuckets[ip]; !exists && len(s.rlBuckets) >= maxIPBuckets {
		cutoff := now.Add(-10 * time.Minute)
		for k, b := range s.rlBuckets {
			if b.lastSeen.Before(cutoff) {
				delete(s.rlBuckets, k)
			}
		}
		for k := range s.rlBuckets {
			if len(s.rlBuckets) < maxIPBuckets {
				break
			}
			delete(s.rlBuckets, k)
		}
	}
	burst := float64(s.cfg.RateLimitBurst)
	b, ok := s.rlBuckets[ip]
	if !ok {
		b = &ipBucket{tokens: burst, lastSeen: now}
		s.rlBuckets[ip] = b
	} else {
		elapsed := now.Sub(b.lastSeen).Seconds()
		if elapsed > 0 {
			b.tokens += elapsed * s.cfg.RateLimitRPS
			if b.tokens > burst {
				b.tokens = burst
			}
		}
		b.lastSeen = now
	}
	if b.tokens < 1.0 {
		return false
	}
	b.tokens -= 1.0
	return true
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'; sandbox")
	w.Header().Set("Cross-Origin-Resource-Policy", "cross-origin")
	if r.TLS != nil || (s.cfg.TrustForwardedHeaders && strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")) {
		w.Header().Set("Strict-Transport-Security", "max-age=63072000; includeSubDomains")
	}
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-SHA-256, X-Content-Length, X-Content-Type, Idempotency-Key, If-Match")
	w.Header().Set("Access-Control-Expose-Headers", "ETag, X-Reason, X-Request-Id, Retry-After")
	w.Header().Set("Access-Control-Max-Age", "86400")
	w.Header().Set("Vary", "Origin, Authorization")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	isHealthProbe := (r.Method == http.MethodGet || r.Method == http.MethodHead) &&
		(r.URL.Path == "/health" || r.URL.Path == "/v1/healthz")
	if !isHealthProbe {
		if !s.allowRequest(s.clientIPFromRequest(r), s.now()) {
			w.Header().Set("Retry-After", "1")
			writeError(w, http.StatusTooManyRequests, "rate_limited", "per-IP request rate exceeded", true)
			return
		}
	}
	if r.Body != nil {
		r.Body = http.MaxBytesReader(w, r.Body, MaxBlossomBlobBytes)
	}
	s.mux.ServeHTTP(w, r)
}

func (s *Server) registerRoutes() {
	// Public & Bootstrap
	s.mux.HandleFunc("GET /health", s.handleHealth)
	s.mux.HandleFunc("GET /v1/healthz", s.handleHealth)
	s.mux.HandleFunc("GET /v1/capabilities", s.handleCapabilities)
	s.mux.HandleFunc("GET /v1/relays/bootstrap", s.handleBootstrapRelays)
	s.mux.HandleFunc("GET /v1/provision", s.handleProvision)
	s.mux.HandleFunc("GET /.well-known/nostr.json", s.handleNip05Directory)
	s.mux.HandleFunc("GET /invite", s.handleInviteLanding)
	s.mux.HandleFunc("GET /.well-known/assetlinks.json", s.handleAssetLinks)
	s.mux.HandleFunc("GET /.well-known/apple-app-site-association", s.handleAppleAppSiteAssociation)

	// Auxiliary Sessions, Devices, Preferences, Push, Diagnostics (api/relaychat-services.openapi.yaml)
	s.mux.HandleFunc("POST /v1/sessions/challenges", s.handleIssueChallenge)
	s.mux.HandleFunc("POST /v1/sessions", s.handleEstablishSession)
	s.mux.HandleFunc("POST /v1/sessions/refresh", s.handleRefreshSession)
	s.mux.HandleFunc("GET /v1/sessions/current", s.handleCurrentSession)
	s.mux.HandleFunc("DELETE /v1/sessions/current", s.handleRevokeCurrentSession)
	s.mux.HandleFunc("GET /v1/devices", s.handleListDevices)
	s.mux.HandleFunc("PATCH /v1/devices/{device_id}", s.handleRenameDevice)
	s.mux.HandleFunc("DELETE /v1/devices/{device_id}", s.handleRevokeDevice)
	s.mux.HandleFunc("POST /v1/devices/{device_id}/push", s.handleRegisterPush)
	s.mux.HandleFunc("DELETE /v1/devices/{device_id}/push", s.handleDeletePush)
	s.mux.HandleFunc("GET /v1/preferences", s.handleGetPreferences)
	s.mux.HandleFunc("PUT /v1/preferences", s.handlePutPreferences)
	s.mux.HandleFunc("POST /v1/diagnostics", s.handleDiagnostics)
	s.mux.HandleFunc("POST /v1/push/wake", s.handleWakePush)

	// Call Admission (api/relaychat-calls.openapi.yaml)
	s.mux.HandleFunc("POST /v1/calls", s.handleCreateCall)
	s.mux.HandleFunc("GET /v1/calls/{call_id}", s.handleGetCall)
	s.mux.HandleFunc("PATCH /v1/calls/{call_id}", s.handleUpdateCall)
	s.mux.HandleFunc("DELETE /v1/calls/{call_id}", s.handleEndCall)
	s.mux.HandleFunc("POST /v1/calls/{call_id}/join", s.handleJoinCall)
	s.mux.HandleFunc("POST /v1/calls/{call_id}/participants/{participant_id}/leave", s.handleLeaveCall)

	// Blossom Ciphertext Media Server (BUD-01 / BUD-02 / BUD-06 / BUD-11)
	// Note: In Go net/http ServeMux, "GET /{sha256}" automatically serves both GET and HEAD.
	s.mux.HandleFunc("HEAD /upload", s.handleBlossomPreflight)
	s.mux.HandleFunc("PUT /upload", s.handleBlossomUpload)
	s.mux.HandleFunc("GET /list/{pubkey}", s.handleBlossomList)
	s.mux.HandleFunc("PUT /{sha256}", s.handleBlossomUpload)
	s.mux.HandleFunc("GET /{sha256}", s.handleBlossomGet)
	s.mux.HandleFunc("DELETE /{sha256}", s.handleBlossomDelete)
}

func (s *Server) now() time.Time {
	return s.cfg.NowFunc().UTC()
}

func (s *Server) exactURL(r *http.Request) string {
	if s.cfg.PublicBaseURL != "" {
		return strings.TrimRight(s.cfg.PublicBaseURL, "/") + r.URL.RequestURI()
	}
	scheme := "http"
	if r.TLS != nil || (s.cfg.TrustForwardedHeaders && strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")) {
		scheme = "https"
	}
	return fmt.Sprintf("%s://%s%s", scheme, sanitizeRequestHost(r.Host), r.URL.RequestURI())
}

func (s *Server) serverOrigin(r *http.Request) string {
	if s.cfg.PublicBaseURL != "" {
		return strings.TrimRight(s.cfg.PublicBaseURL, "/")
	}
	scheme := "http"
	if r.TLS != nil || (s.cfg.TrustForwardedHeaders && strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https")) {
		scheme = "https"
	}
	return fmt.Sprintf("%s://%s", scheme, sanitizeRequestHost(r.Host))
}

type apiError struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"request_id"`
	Retryable bool   `json:"retryable"`
}

func writeError(w http.ResponseWriter, status int, code, msg string, retryable bool) {
	reqID := uuid.NewString()
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("X-Request-Id", reqID)
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(apiError{
		Code:      code,
		Message:   msg,
		RequestID: reqID,
		Retryable: retryable,
	})
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func readBoundedBody(r *http.Request, limit int64) ([]byte, int, string, error) {
	raw, err := io.ReadAll(io.LimitReader(r.Body, limit+1))
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return nil, http.StatusRequestEntityTooLarge, "payload_too_large", err
		}
		return nil, http.StatusBadRequest, "invalid_request", err
	}
	if int64(len(raw)) > limit {
		return nil, http.StatusRequestEntityTooLarge, "payload_too_large", errors.New("body exceeds limit")
	}
	return raw, 0, "", nil
}

func decodeStrictJSON(raw []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if dec.More() {
		return errors.New("trailing JSON data")
	}
	return nil
}

func requireIdempotencyKey(r *http.Request) (string, error) {
	k := strings.TrimSpace(r.Header.Get("Idempotency-Key"))
	if len(k) < 16 || len(k) > 128 {
		return "", errors.New("missing or invalid Idempotency-Key")
	}
	for i := 0; i < len(k); i++ {
		if k[i] <= 0x20 || k[i] >= 0x7f {
			return "", errors.New("invalid characters in Idempotency-Key")
		}
	}
	return k, nil
}

func parseIfMatchRevision(r *http.Request) (int64, error) {
	m := reETag.FindStringSubmatch(strings.TrimSpace(r.Header.Get("If-Match")))
	if len(m) != 2 {
		return 0, errors.New("invalid If-Match header")
	}
	rev, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil || rev < 1 {
		return 0, errors.New("invalid revision")
	}
	return rev, nil
}

// === Public & Bootstrap ===

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func (s *Server) handleCapabilities(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"api_version":       "v1",
		"optional_services": []string{"preferences", "device_labels", "diagnostics", "push"},
		"max_body_bytes":    MaxJSONBodyBytes,
	})
}

func (s *Server) handleBootstrapRelays(w http.ResponseWriter, r *http.Request) {
	origin := s.serverOrigin(r)
	writeJSON(w, http.StatusOK, map[string]any{
		"relays":      s.cfg.BootstrapRelays,
		"blossom_url": origin,
		"call_url":    origin,
		"service_url": origin,
	})
}

// ProvisionURI builds a 1-scan `relaychat://provision?...` client onboarding URI.
func (s *Server) ProvisionURI(origin string) string {
	q := url.Values{}
	if len(s.cfg.BootstrapRelays) > 0 {
		q.Set("relays", strings.Join(s.cfg.BootstrapRelays, ","))
	}
	base := strings.TrimRight(strings.TrimSpace(origin), "/")
	if base == "" {
		base = strings.TrimRight(strings.TrimSpace(s.cfg.PublicBaseURL), "/")
	}
	if base != "" {
		q.Set("service", base)
		q.Set("blossom", base)
		q.Set("call", base)
	}
	return (&url.URL{Scheme: "relaychat", Host: "provision", RawQuery: q.Encode()}).String()
}

func (s *Server) handleProvision(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	origin := s.serverOrigin(r)
	writeJSON(w, http.StatusOK, map[string]any{
		"provision_uri": s.ProvisionURI(origin),
		"relays":        s.cfg.BootstrapRelays,
		"service_url":   origin,
		"sfu_url":       strings.TrimSpace(s.cfg.SFUURL),
	})
}

// handleNip05Directory serves a built-in self-hosted team NIP-05 directory (`/.well-known/nostr.json`).
func (s *Server) handleNip05Directory(w http.ResponseWriter, r *http.Request) {
	names := make(map[string]string)
	relays := make(map[string][]string)
	queryName := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("name")))
	for member, rawPub := range s.cfg.NIP05Directory {
		normName := strings.ToLower(strings.TrimSpace(member))
		normPub := strings.ToLower(strings.TrimSpace(rawPub))
		if normName == "" || !reHex64.MatchString(normPub) {
			continue
		}
		if queryName != "" && queryName != normName {
			continue
		}
		names[normName] = normPub
		if len(s.cfg.BootstrapRelays) > 0 {
			relays[normPub] = s.cfg.BootstrapRelays
		}
	}
	w.Header().Set("Cache-Control", "public, max-age=60")
	writeJSON(w, http.StatusOK, map[string]any{
		"names":  names,
		"relays": relays,
	})
}

func htmlEscapeMinimal(s string) string {
	r := strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		">", "&gt;",
		`"`, "&quot;",
		"'", "&#39;",
	)
	return r.Replace(s)
}

// handleInviteLanding serves a zero-tracker HTTPS invite page that launches `relaychat://`
// for adding a contact (`?id=...&name=...`) or applying self-host provisioning (`?mode=provision`).
func (s *Server) handleInviteLanding(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")

	origin := s.serverOrigin(r)
	id := strings.TrimSpace(r.URL.Query().Get("id"))
	name := strings.TrimSpace(r.URL.Query().Get("name"))
	if len(name) > 80 || hasControlChars(name) {
		name = ""
	}
	var deepLink string
	var heading string
	var subtitle string
	if id != "" && len(id) <= 160 && !hasControlChars(id) {
		q := url.Values{}
		q.Set("id", id)
		if name != "" {
			q.Set("name", name)
		}
		deepLink = (&url.URL{Scheme: "relaychat", Host: "add", RawQuery: q.Encode()}).String()
		if name != "" {
			heading = "Connect with " + htmlEscapeMinimal(name)
		} else {
			heading = "Add Contact on RelayChat"
		}
		subtitle = "End-to-end encrypted messaging with zero phone number required."
	} else {
		deepLink = s.ProvisionURI(origin)
		heading = "Join Private RelayChat Server"
		subtitle = "One tap configures private relays, encrypted media storage, and calling."
	}
	escapedLink := htmlEscapeMinimal(deepLink)
	page := "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" +
		"<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" +
		"<title>RelayChat Invite</title>" +
		"<style>body{font-family:system-ui,-apple-system,sans-serif;background:#0F1216;color:#EEF1F4;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:24px}" +
		".card{max-width:420px;width:100%;background:#181D24;border:1px solid #2A323D;border-radius:20px;padding:28px;text-align:center}" +
		"h1{font-size:22px;margin:0 0 10px}p{color:#9BA6B2;font-size:14px;line-height:1.5;margin:0 0 22px}" +
		".btn{display:inline-block;background:#07C160;color:#fff;text-decoration:none;font-weight:600;padding:12px 24px;border-radius:12px}" +
		"code{display:block;margin-top:18px;padding:10px;background:#0F1216;border-radius:10px;font-size:11px;word-break:break-all;color:#A8F0C6}</style>" +
		"</head><body><div class=\"card\"><h1>" + heading + "</h1><p>" + subtitle +
		"</p><a class=\"btn\" href=\"" + escapedLink + "\">Open in RelayChat</a>" +
		"<code>" + escapedLink + "</code></div></body></html>"
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(page))
}

func (s *Server) handleAssetLinks(w http.ResponseWriter, _ *http.Request) {
	if strings.TrimSpace(s.cfg.AndroidPackageCertSHA256) == "" {
		writeJSON(w, http.StatusOK, []any{})
		return
	}
	writeJSON(w, http.StatusOK, []map[string]any{{
		"relation": []string{"delegate_permission/common.handle_all_urls"},
		"target": map[string]any{
			"namespace":                "android_app",
			"package_name":             "io.relaychat.app",
			"sha256_cert_fingerprints": []string{strings.TrimSpace(s.cfg.AndroidPackageCertSHA256)},
		},
	}})
}

func (s *Server) handleAppleAppSiteAssociation(w http.ResponseWriter, _ *http.Request) {
	apps := []string{}
	if id := strings.TrimSpace(s.cfg.AppleAppID); id != "" {
		apps = append(apps, id)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"applinks": map[string]any{
			"details": []map[string]any{{
				"appIDs":     apps,
				"components": []map[string]any{{"/": "/invite*"}},
			}},
		},
	})
}

// === Auxiliary Service Auth Helpers ===

type authSession struct {
	SessionID        string
	FamilyID         string
	UserID           string
	DeviceID         string
	NostrPublicKey   string
	AccessExpiresAt  time.Time
	RefreshExpiresAt time.Time
}

func (s *Server) requireBearerSession(r *http.Request) (*authSession, error) {
	hdr := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(hdr) > 512 {
		return nil, nostrauth.ErrUnauthorized
	}
	parts := strings.SplitN(hdr, " ", 2)
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
		return nil, nostrauth.ErrUnauthorized
	}
	rawTok := strings.TrimSpace(parts[1])
	if !isBase64URLToken(rawTok, 32, 256) {
		return nil, nostrauth.ErrUnauthorized
	}
	digest := nostrauth.SHA256Bytes([]byte(rawTok))
	var sess authSession
	var accessExpStr, refreshExpStr string
	var sessRevoked, famRevoked, devRevoked, userDisabled sql.NullString
	err := s.store.QueryRow(`
		SELECT ss.session_id, ss.family_id, ss.user_id, ss.device_id, u.nostr_public_key,
		       ss.access_expires_at, ss.refresh_expires_at,
		       ss.revoked_at, sf.revoked_at, sd.revoked_at, u.disabled_at
		FROM service_sessions ss
		JOIN service_session_families sf ON sf.family_id = ss.family_id
		JOIN service_devices sd ON sd.device_id = ss.device_id AND sd.user_id = ss.user_id
		JOIN service_users u ON u.user_id = ss.user_id
		WHERE ss.access_token_digest = ?`,
		digest[:],
	).Scan(
		&sess.SessionID, &sess.FamilyID, &sess.UserID, &sess.DeviceID, &sess.NostrPublicKey,
		&accessExpStr, &refreshExpStr,
		&sessRevoked, &famRevoked, &devRevoked, &userDisabled,
	)
	if err != nil {
		return nil, nostrauth.ErrUnauthorized
	}
	if sessRevoked.Valid || famRevoked.Valid || devRevoked.Valid || userDisabled.Valid {
		return nil, nostrauth.ErrUnauthorized
	}
	sess.AccessExpiresAt, err = time.Parse(time.RFC3339Nano, accessExpStr)
	if err != nil || !sess.AccessExpiresAt.After(s.now()) {
		return nil, nostrauth.ErrUnauthorized
	}
	sess.RefreshExpiresAt, _ = time.Parse(time.RFC3339Nano, refreshExpStr)
	return &sess, nil
}

func (s *Server) checkServiceIdempotency(userID, deviceID, op, idemKey string, reqDigest [32]byte) (bool, int, []byte, error) {
	var storedDigest, cipherBlob []byte
	var status int
	err := s.store.QueryRow(`
		SELECT request_digest, response_cipher, response_status
		FROM service_idempotency
		WHERE user_id = ? AND device_id = ? AND operation = ? AND idempotency_key = ? AND expires_at > ?`,
		userID, deviceID, op, idemKey, formatSQLTime(s.now()),
	).Scan(&storedDigest, &cipherBlob, &status)
	if errors.Is(err, sql.ErrNoRows) {
		return false, 0, nil, nil
	}
	if err != nil {
		return false, 0, nil, err
	}
	if !hmac.Equal(storedDigest, reqDigest[:]) {
		return false, http.StatusConflict, nil, errors.New("idempotency_conflict")
	}
	aad := []byte("svc-idem:" + userID + ":" + deviceID + ":" + op + ":" + idemKey)
	plain, err := nostrauth.OpenGCM(s.cfg.AtRestMasterKey, aad, cipherBlob)
	if err != nil {
		return false, 0, nil, err
	}
	return true, status, plain, nil
}

func (s *Server) storeServiceIdempotency(userID, deviceID, op, idemKey string, reqDigest [32]byte, status int, respJSON []byte) error {
	aad := []byte("svc-idem:" + userID + ":" + deviceID + ":" + op + ":" + idemKey)
	cipherBlob, err := nostrauth.SealGCM(s.cfg.AtRestMasterKey, aad, respJSON)
	if err != nil {
		return err
	}
	now := s.now()
	_, err = s.store.Exec(`
		INSERT INTO service_idempotency(
			user_id, device_id, operation, idempotency_key, request_digest,
			response_cipher, response_status, created_at, expires_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(user_id, device_id, operation, idempotency_key) DO UPDATE SET
			request_digest = excluded.request_digest,
			response_cipher = excluded.response_cipher,
			response_status = excluded.response_status,
			created_at = excluded.created_at,
			expires_at = excluded.expires_at`,
		userID, deviceID, op, idemKey, reqDigest[:],
		cipherBlob, status, formatSQLTime(now), formatSQLTime(now.Add(24*time.Hour)),
	)
	return err
}

// === Auxiliary Endpoints ===

func (s *Server) handleIssueChallenge(w http.ResponseWriter, r *http.Request) {
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	var req struct {
		NostrPublicKey  string `json:"nostr_public_key"`
		DevicePublicKey string `json:"device_public_key"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "malformed challenge request", false)
		return
	}
	req.NostrPublicKey = strings.ToLower(strings.TrimSpace(req.NostrPublicKey))
	if !reHex64.MatchString(req.NostrPublicKey) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid nostr_public_key", false)
		return
	}
	devPub, err := nostrauth.DecodeEd25519PublicKey(req.DevicePublicKey)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid device_public_key", false)
		return
	}

	now := s.now()
	nowSQL := formatSQLTime(now)
	var pendingCount int
	if err := s.store.QueryRow(`
		SELECT COUNT(*) FROM service_auth_challenges
		WHERE claimed_nostr_public_key = ? AND consumed_at IS NULL AND expires_at > ?`,
		req.NostrPublicKey, nowSQL,
	).Scan(&pendingCount); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query challenges failed", true)
		return
	}
	if pendingCount >= maxActiveChallenges {
		w.Header().Set("Retry-After", "5")
		writeError(w, http.StatusTooManyRequests, "rate_limited", "too many pending auth challenges for identity", true)
		return
	}

	nonce, nonceDigest, err := nostrauth.RandomTokenBase64URL(32)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "rng failure", true)
		return
	}
	challengeID := uuid.NewString()
	exp := now.Add(ChallengeTTL)
	audience := s.serverOrigin(r) + "/v1/sessions"

	if _, err := s.store.Exec(`
		INSERT INTO service_auth_challenges(
			challenge_id, claimed_nostr_public_key, device_public_key, nonce_digest, audience, created_at, expires_at
		) VALUES (?, ?, ?, ?, ?, ?, ?)`,
		challengeID, req.NostrPublicKey, []byte(devPub), nonceDigest[:], audience,
		nowSQL, formatSQLTime(exp),
	); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "persist challenge failed", true)
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusCreated, map[string]any{
		"challenge_id": challengeID,
		"nonce":        nonce,
		"audience":     audience,
		"expires_at":   exp.Format(time.RFC3339),
	})
}

func (s *Server) handleEstablishSession(w http.ResponseWriter, r *http.Request) {
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, raw, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 authorization", false)
		return
	}

	var req struct {
		ChallengeID     string `json:"challenge_id"`
		NostrPublicKey  string `json:"nostr_public_key"`
		DevicePublicKey string `json:"device_public_key"`
		DeviceLabel     string `json:"device_label"`
		DeviceProofJWS  string `json:"device_proof_jws"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "malformed session request", false)
		return
	}
	req.NostrPublicKey = strings.ToLower(strings.TrimSpace(req.NostrPublicKey))
	if req.NostrPublicKey != ev.PubKey {
		writeError(w, http.StatusUnauthorized, "unauthorized", "NIP-98 pubkey mismatch", false)
		return
	}
	if _, err := uuid.Parse(strings.TrimSpace(req.ChallengeID)); err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "unknown challenge", false)
		return
	}
	req.ChallengeID = strings.TrimSpace(req.ChallengeID)
	if l := len(strings.TrimSpace(req.DeviceLabel)); l < 1 || l > 80 || hasControlChars(req.DeviceLabel) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid device_label", false)
		return
	}
	devPub, err := nostrauth.DecodeEd25519PublicKey(req.DevicePublicKey)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid device_public_key", false)
		return
	}

	now := s.now()
	reqDigest := nostrauth.SHA256Bytes(raw)

	// Check existing user/device for idempotent duplicate before consuming challenge
	var existingUserID, existingDeviceID string
	if err := s.store.QueryRow(`
		SELECT u.user_id, d.device_id
		FROM service_users u
		JOIN service_devices d ON d.user_id = u.user_id
		WHERE u.nostr_public_key = ? AND d.public_key = ?`,
		req.NostrPublicKey, []byte(devPub),
	).Scan(&existingUserID, &existingDeviceID); err == nil {
		hit, status, cachedBody, idemErr := s.checkServiceIdempotency(existingUserID, existingDeviceID, "establishSession", idemKey, reqDigest)
		if idemErr != nil {
			writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
			return
		}
		if hit {
			w.Header().Set("Cache-Control", "no-store")
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(status)
			_, _ = w.Write(cachedBody)
			return
		}
	}

	// Prevent NIP-98 event replay under another idempotency key
	var replayExists int
	if err := s.store.QueryRow(`SELECT 1 FROM service_auth_replays WHERE event_id = ?`, ev.ID).Scan(&replayExists); err == nil {
		writeError(w, http.StatusConflict, "replay_detected", "NIP-98 proof already used", false)
		return
	}

	var claimedNostr, audience, expStr string
	var storedDevPub, nonceDigestSlice []byte
	var consumedAt sql.NullString
	err = s.store.QueryRow(`
		SELECT claimed_nostr_public_key, device_public_key, nonce_digest, audience, expires_at, consumed_at
		FROM service_auth_challenges WHERE challenge_id = ?`,
		req.ChallengeID,
	).Scan(&claimedNostr, &storedDevPub, &nonceDigestSlice, &audience, &expStr, &consumedAt)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "unknown challenge", false)
		return
	}
	if consumedAt.Valid {
		writeError(w, http.StatusConflict, "replay_detected", "challenge already consumed", false)
		return
	}
	expTime, err := time.Parse(time.RFC3339Nano, expStr)
	if err != nil || !expTime.After(now) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "challenge expired", false)
		return
	}
	if claimedNostr != req.NostrPublicKey || !bytes.Equal(storedDevPub, devPub) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "challenge binding mismatch", false)
		return
	}
	var nonceDigest [32]byte
	copy(nonceDigest[:], nonceDigestSlice)
	if err := nostrauth.VerifyDeviceProofJWS(
		req.DeviceProofJWS, req.DevicePublicKey, req.ChallengeID, nonceDigest, audience, req.NostrPublicKey, now,
	); err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid EdDSA device proof JWS", false)
		return
	}

	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()

	res, err := tx.Exec(`UPDATE service_auth_challenges SET consumed_at = ? WHERE challenge_id = ? AND consumed_at IS NULL`,
		formatSQLTime(now), req.ChallengeID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "consume challenge failed", true)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeError(w, http.StatusConflict, "replay_detected", "challenge concurrently consumed", false)
		return
	}

	if _, err := tx.Exec(`INSERT INTO service_auth_replays(event_id, public_key, operation, applied_at, expires_at) VALUES (?, ?, 'establishSession', ?, ?)`,
		ev.ID, ev.PubKey, formatSQLTime(now), formatSQLTime(now.Add(5*time.Minute))); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "NIP-98 proof already used", false)
		return
	}

	userID := uuid.NewString()
	var userDisabled sql.NullString
	err = tx.QueryRow(`SELECT user_id, disabled_at FROM service_users WHERE nostr_public_key = ?`, req.NostrPublicKey).Scan(&userID, &userDisabled)
	if errors.Is(err, sql.ErrNoRows) {
		userID = uuid.NewString()
		if _, err := tx.Exec(`INSERT INTO service_users(user_id, nostr_public_key, created_at) VALUES (?, ?, ?)`,
			userID, req.NostrPublicKey, formatSQLTime(now)); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "insert user failed", true)
			return
		}
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query user failed", true)
		return
	} else if userDisabled.Valid {
		writeError(w, http.StatusForbidden, "forbidden", "user account has been disabled", false)
		return
	}

	deviceID := uuid.NewString()
	var revokedAt sql.NullString
	err = tx.QueryRow(`SELECT device_id, revoked_at FROM service_devices WHERE user_id = ? AND public_key = ?`, userID, []byte(devPub)).Scan(&deviceID, &revokedAt)
	if errors.Is(err, sql.ErrNoRows) {
		var activeDevices int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM service_devices WHERE user_id = ? AND revoked_at IS NULL`, userID).Scan(&activeDevices); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "count devices failed", true)
			return
		}
		if activeDevices >= maxDevicesPerUser {
			writeError(w, http.StatusConflict, "capacity_exceeded", "maximum active devices per user reached", false)
			return
		}
		deviceID = uuid.NewString()
		if _, err := tx.Exec(`INSERT INTO service_devices(device_id, user_id, public_key, label, revision, created_at) VALUES (?, ?, ?, ?, 1, ?)`,
			deviceID, userID, []byte(devPub), strings.TrimSpace(req.DeviceLabel), formatSQLTime(now)); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "insert device failed", true)
			return
		}
	} else if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query device failed", true)
		return
	} else if revokedAt.Valid {
		writeError(w, http.StatusForbidden, "forbidden", "device has been revoked", false)
		return
	}

	// Cap active session families per device by revoking the oldest excess families.
	nowSQL := formatSQLTime(now)
	if famRows, famErr := tx.Query(`
		SELECT family_id FROM service_session_families
		WHERE user_id = ? AND device_id = ? AND revoked_at IS NULL AND expires_at > ?
		ORDER BY created_at DESC`,
		userID, deviceID, nowSQL,
	); famErr == nil {
		var excessFamilies []string
		idx := 0
		for famRows.Next() {
			var fid string
			if famRows.Scan(&fid) == nil {
				idx++
				if idx >= maxFamiliesPerDevice {
					excessFamilies = append(excessFamilies, fid)
				}
			}
		}
		_ = famRows.Close()
		for _, fid := range excessFamilies {
			if _, err := tx.Exec(`UPDATE service_session_families SET revoked_at = ? WHERE family_id = ?`, nowSQL, fid); err != nil {
				writeError(w, http.StatusInternalServerError, "internal_error", "revoke excess family failed", true)
				return
			}
			if _, err := tx.Exec(`UPDATE service_sessions SET revoked_at = ? WHERE family_id = ?`, nowSQL, fid); err != nil {
				writeError(w, http.StatusInternalServerError, "internal_error", "revoke excess sessions failed", true)
				return
			}
		}
	}

	familyID := uuid.NewString()
	sessionID := uuid.NewString()
	accessToken, accessDigest, err := nostrauth.RandomTokenBase64URL(32)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "token gen failed", true)
		return
	}
	refreshToken, refreshDigest, err := nostrauth.RandomTokenBase64URL(32)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "token gen failed", true)
		return
	}
	accessExp := now.Add(AccessTokenTTL)
	refreshExp := now.Add(RefreshTokenTTL)

	if _, err := tx.Exec(`INSERT INTO service_session_families(family_id, user_id, device_id, created_at, expires_at) VALUES (?, ?, ?, ?, ?)`,
		familyID, userID, deviceID, formatSQLTime(now), formatSQLTime(refreshExp)); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "insert family failed", true)
		return
	}
	if _, err := tx.Exec(`
		INSERT INTO service_sessions(
			session_id, family_id, user_id, device_id, access_token_digest, refresh_token_digest,
			created_at, access_expires_at, refresh_expires_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		sessionID, familyID, userID, deviceID, accessDigest[:], refreshDigest[:],
		formatSQLTime(now), formatSQLTime(accessExp), formatSQLTime(refreshExp),
	); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "insert session failed", true)
		return
	}

	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}

	respObj := map[string]any{
		"session_id":         sessionID,
		"device_id":          deviceID,
		"access_token":       accessToken,
		"refresh_token":      refreshToken,
		"token_type":         "Bearer",
		"expires_in":         int(AccessTokenTTL.Seconds()),
		"refresh_expires_in": int(RefreshTokenTTL.Seconds()),
	}
	respBytes, _ := json.Marshal(respObj)
	_ = s.storeServiceIdempotency(userID, deviceID, "establishSession", idemKey, reqDigest, http.StatusCreated, respBytes)

	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(respBytes)
}

func (s *Server) revokeSessionFamily(now time.Time, familyID string) error {
	tx, err := s.store.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	nowSQL := formatSQLTime(now)
	if _, err := tx.Exec(`UPDATE service_session_families SET revoked_at = COALESCE(revoked_at, ?) WHERE family_id = ?`, nowSQL, familyID); err != nil {
		return err
	}
	if _, err := tx.Exec(`UPDATE service_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE family_id = ?`, nowSQL, familyID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Server) handleRefreshSession(w http.ResponseWriter, r *http.Request) {
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	var req struct {
		RefreshToken string `json:"refresh_token"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || !isBase64URLToken(req.RefreshToken, 32, 256) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid refresh request", false)
		return
	}
	refDigest := nostrauth.SHA256Bytes([]byte(req.RefreshToken))
	reqDigest := nostrauth.SHA256Bytes(raw)
	now := s.now()

	var oldSessID, familyID, userID, deviceID, famExpStr, refExpStr string
	var sessRevoked, famRevoked, devRevoked, userDisabled, replacedBy sql.NullString
	err = s.store.QueryRow(`
		SELECT ss.session_id, ss.family_id, ss.user_id, ss.device_id, sf.expires_at, ss.refresh_expires_at,
		       ss.revoked_at, sf.revoked_at, sd.revoked_at, su.disabled_at, ss.replaced_by
		FROM service_sessions ss
		JOIN service_session_families sf ON sf.family_id = ss.family_id
		JOIN service_devices sd ON sd.user_id = ss.user_id AND sd.device_id = ss.device_id
		JOIN service_users su ON su.user_id = ss.user_id
		WHERE ss.refresh_token_digest = ?`,
		refDigest[:],
	).Scan(&oldSessID, &familyID, &userID, &deviceID, &famExpStr, &refExpStr, &sessRevoked, &famRevoked, &devRevoked, &userDisabled, &replacedBy)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "unknown refresh token", false)
		return
	}
	if devRevoked.Valid || userDisabled.Valid {
		writeError(w, http.StatusUnauthorized, "unauthorized", "device or user revoked", false)
		return
	}

	// Idempotent duplicate recovery BEFORE replay family revocation
	hit, status, cachedBody, idemErr := s.checkServiceIdempotency(userID, deviceID, "refreshSession", idemKey, reqDigest)
	if idemErr != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
		return
	}
	if hit {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(cachedBody)
		return
	}

	// Replay under another key revokes the ENTIRE session family!
	if replacedBy.Valid || sessRevoked.Valid || famRevoked.Valid {
		if err := s.revokeSessionFamily(now, familyID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "revoke session family failed", true)
			return
		}
		writeError(w, http.StatusConflict, "replay_detected", "refresh token replay revoked session family", false)
		return
	}

	famExp, err := time.Parse(time.RFC3339Nano, famExpStr)
	if err != nil || !famExp.After(now) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "session family expired", false)
		return
	}
	refExp, err := time.Parse(time.RFC3339Nano, refExpStr)
	if err != nil || !refExp.After(now) {
		writeError(w, http.StatusUnauthorized, "unauthorized", "refresh token expired", false)
		return
	}

	newSessID := uuid.NewString()
	accessToken, accessDigest, err := nostrauth.RandomTokenBase64URL(32)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "token gen failed", true)
		return
	}
	newRefresh, newRefreshDigest, err := nostrauth.RandomTokenBase64URL(32)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "token gen failed", true)
		return
	}
	accessExp := now.Add(AccessTokenTTL)
	if accessExp.After(famExp) {
		accessExp = famExp
	}
	// Do not extend original family lifetime
	newRefreshExp := famExp

	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.Exec(`
		INSERT INTO service_sessions(
			session_id, family_id, user_id, device_id, access_token_digest, refresh_token_digest,
			created_at, access_expires_at, refresh_expires_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		newSessID, familyID, userID, deviceID, accessDigest[:], newRefreshDigest[:],
		formatSQLTime(now), formatSQLTime(accessExp), formatSQLTime(newRefreshExp),
	); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "insert rotated session failed", true)
		return
	}
	res, err := tx.Exec(`UPDATE service_sessions SET replaced_by = ?, revoked_at = ? WHERE session_id = ? AND replaced_by IS NULL AND revoked_at IS NULL`,
		newSessID, formatSQLTime(now), oldSessID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "mark replaced failed", true)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		_ = tx.Rollback()
		if err := s.revokeSessionFamily(now, familyID); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "revoke session family failed", true)
			return
		}
		writeError(w, http.StatusConflict, "replay_detected", "refresh token replay revoked session family", false)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}

	remRefresh := max(1, int(newRefreshExp.Sub(now).Seconds()))
	remAccess := max(1, int(accessExp.Sub(now).Seconds()))
	respObj := map[string]any{
		"session_id":         newSessID,
		"device_id":          deviceID,
		"access_token":       accessToken,
		"refresh_token":      newRefresh,
		"token_type":         "Bearer",
		"expires_in":         remAccess,
		"refresh_expires_in": remRefresh,
	}
	respBytes, _ := json.Marshal(respObj)
	_ = s.storeServiceIdempotency(userID, deviceID, "refreshSession", idemKey, reqDigest, http.StatusOK, respBytes)

	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(respBytes)
}

func (s *Server) handleCurrentSession(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{
		"session_id":        sess.SessionID,
		"device_id":         sess.DeviceID,
		"nostr_public_key":  sess.NostrPublicKey,
		"access_expires_at": sess.AccessExpiresAt.Format(time.RFC3339),
	})
}

func (s *Server) handleRevokeCurrentSession(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	now := formatSQLTime(s.now())
	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`UPDATE service_session_families SET revoked_at = COALESCE(revoked_at, ?) WHERE family_id = ?`, now, sess.FamilyID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke family failed", true)
		return
	}
	if _, err := tx.Exec(`UPDATE service_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE family_id = ?`, now, sess.FamilyID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke sessions failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type deviceCursorPayload struct {
	CreatedAt string `json:"created_at"`
	DeviceID  string `json:"device_id"`
}

func (s *Server) encodeDeviceCursor(userID, createdAt, deviceID string) string {
	raw, _ := json.Marshal(deviceCursorPayload{
		CreatedAt: createdAt,
		DeviceID:  deviceID,
	})
	payloadB64 := base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, s.cfg.AtRestMasterKey[:])
	mac.Write([]byte("devices_cursor:"))
	mac.Write([]byte(userID))
	mac.Write([]byte(":"))
	mac.Write([]byte(payloadB64))
	sigB64 := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return payloadB64 + "." + sigB64
}

func (s *Server) decodeDeviceCursor(userID, cursor string) (*deviceCursorPayload, error) {
	parts := strings.Split(strings.TrimSpace(cursor), ".")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return nil, errors.New("invalid cursor")
	}
	gotSig, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, errors.New("invalid cursor")
	}
	mac := hmac.New(sha256.New, s.cfg.AtRestMasterKey[:])
	mac.Write([]byte("devices_cursor:"))
	mac.Write([]byte(userID))
	mac.Write([]byte(":"))
	mac.Write([]byte(parts[0]))
	if !hmac.Equal(gotSig, mac.Sum(nil)) {
		return nil, errors.New("invalid cursor")
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return nil, errors.New("invalid cursor")
	}
	var payload deviceCursorPayload
	if err := json.Unmarshal(raw, &payload); err != nil || payload.CreatedAt == "" || payload.DeviceID == "" {
		return nil, errors.New("invalid cursor")
	}
	if _, err := time.Parse(time.RFC3339Nano, payload.CreatedAt); err != nil {
		return nil, errors.New("invalid cursor")
	}
	if _, err := uuid.Parse(payload.DeviceID); err != nil {
		return nil, errors.New("invalid cursor")
	}
	return &payload, nil
}

func (s *Server) handleListDevices(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	q := r.URL.Query()
	limit := 50
	if rawLimit := strings.TrimSpace(q.Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed < 1 || parsed > 100 {
			writeError(w, http.StatusBadRequest, "invalid_request", "limit must be 1..100", false)
			return
		}
		limit = parsed
	}
	var cursor *deviceCursorPayload
	if rawCursor := strings.TrimSpace(q.Get("cursor")); rawCursor != "" {
		parsed, err := s.decodeDeviceCursor(sess.UserID, rawCursor)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid or foreign pagination cursor", false)
			return
		}
		cursor = parsed
	}

	var rows *sql.Rows
	if cursor != nil {
		rows, err = s.store.Query(`
			SELECT device_id, label, revision, created_at, revoked_at
			FROM service_devices
			WHERE user_id = ? AND (created_at > ? OR (created_at = ? AND device_id > ?))
			ORDER BY created_at ASC, device_id ASC
			LIMIT ?`,
			sess.UserID, cursor.CreatedAt, cursor.CreatedAt, cursor.DeviceID, limit+1,
		)
	} else {
		rows, err = s.store.Query(`
			SELECT device_id, label, revision, created_at, revoked_at
			FROM service_devices
			WHERE user_id = ?
			ORDER BY created_at ASC, device_id ASC
			LIMIT ?`,
			sess.UserID, limit+1,
		)
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query devices failed", true)
		return
	}
	defer rows.Close()

	type devEntry struct {
		rawCreated string
		deviceID   string
		payload    map[string]any
	}
	entries := make([]devEntry, 0, limit+1)
	for rows.Next() {
		var id, label, created string
		var rev int64
		var revoked sql.NullString
		if err := rows.Scan(&id, &label, &rev, &created, &revoked); err != nil {
			continue
		}
		var revVal any = nil
		if revoked.Valid {
			if t, err := time.Parse(time.RFC3339Nano, revoked.String); err == nil {
				revVal = t.Format(time.RFC3339)
			}
		}
		cTime, _ := time.Parse(time.RFC3339Nano, created)
		entries = append(entries, devEntry{
			rawCreated: created,
			deviceID:   id,
			payload: map[string]any{
				"device_id":  id,
				"label":      label,
				"revision":   rev,
				"created_at": cTime.Format(time.RFC3339),
				"revoked_at": revVal,
			},
		})
	}
	if err := rows.Err(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "iterate devices failed", true)
		return
	}
	var nextCursor any = nil
	if len(entries) > limit {
		last := entries[limit-1]
		nextCursor = s.encodeDeviceCursor(sess.UserID, last.rawCreated, last.deviceID)
		entries = entries[:limit]
	}
	items := make([]map[string]any, 0, len(entries))
	for _, e := range entries {
		items = append(items, e.payload)
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{"items": items, "next_cursor": nextCursor})
}

func (s *Server) handleRenameDevice(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	expectedRev, err := parseIfMatchRevision(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	var req struct {
		Label string `json:"label"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || len(strings.TrimSpace(req.Label)) < 1 || len(req.Label) > 80 || hasControlChars(req.Label) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid label", false)
		return
	}
	targetID := r.PathValue("device_id")
	if _, err := uuid.Parse(targetID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "device not found", false)
		return
	}

	var curRev int64
	var created string
	var revoked sql.NullString
	err = s.store.QueryRow(`SELECT revision, created_at, revoked_at FROM service_devices WHERE user_id = ? AND device_id = ?`,
		sess.UserID, targetID).Scan(&curRev, &created, &revoked)
	if errors.Is(err, sql.ErrNoRows) {
		writeError(w, http.StatusNotFound, "not_found", "device not found", false)
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query device failed", true)
		return
	}
	if revoked.Valid {
		writeError(w, http.StatusConflict, "device_revoked", "cannot rename revoked device", false)
		return
	}
	if curRev != expectedRev {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "ETag revision mismatch", false)
		return
	}
	newRev := curRev + 1
	res, err := s.store.Exec(`UPDATE service_devices SET label = ?, revision = ? WHERE user_id = ? AND device_id = ? AND revision = ? AND revoked_at IS NULL`,
		strings.TrimSpace(req.Label), newRev, sess.UserID, targetID, expectedRev)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "update device failed", true)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "ETag revision mismatch", false)
		return
	}
	cTime, _ := time.Parse(time.RFC3339Nano, created)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", fmt.Sprintf(`"%d"`, newRev))
	writeJSON(w, http.StatusOK, map[string]any{
		"device_id":  targetID,
		"label":      strings.TrimSpace(req.Label),
		"revision":   newRev,
		"created_at": cTime.Format(time.RFC3339),
		"revoked_at": nil,
	})
}

func (s *Server) handleRevokeDevice(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	targetID := r.PathValue("device_id")
	if _, err := uuid.Parse(targetID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "device not found", false)
		return
	}
	now := formatSQLTime(s.now())
	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()
	res, err := tx.Exec(`UPDATE service_devices SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND device_id = ?`,
		now, sess.UserID, targetID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke failed", true)
		return
	}
	if n, _ := res.RowsAffected(); n == 0 {
		writeError(w, http.StatusNotFound, "not_found", "device not found", false)
		return
	}
	if _, err := tx.Exec(`UPDATE service_session_families SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND device_id = ?`, now, sess.UserID, targetID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke families failed", true)
		return
	}
	if _, err := tx.Exec(`UPDATE service_sessions SET revoked_at = COALESCE(revoked_at, ?) WHERE user_id = ? AND device_id = ?`, now, sess.UserID, targetID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke sessions failed", true)
		return
	}
	if _, err := tx.Exec(`DELETE FROM service_push_subscriptions WHERE user_id = ? AND device_id = ?`, sess.UserID, targetID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "delete push failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

type prefPayload struct {
	Locale      string `json:"locale"`
	Theme       string `json:"theme"`
	PushPreview string `json:"push_preview"`
}

func validPreferences(p prefPayload) bool {
	return (p.Locale == "zh-CN" || p.Locale == "en") &&
		(p.Theme == "system" || p.Theme == "light" || p.Theme == "dark") &&
		(p.PushPreview == "none" || p.PushPreview == "count")
}

func (s *Server) handleGetPreferences(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	var valJSON, updated string
	var rev int64
	err = s.store.QueryRow(`SELECT value_json, revision, updated_at FROM service_preferences WHERE user_id = ?`, sess.UserID).
		Scan(&valJSON, &rev, &updated)
	if errors.Is(err, sql.ErrNoRows) {
		def := prefPayload{Locale: "zh-CN", Theme: "system", PushPreview: "none"}
		defBytes, _ := json.Marshal(def)
		now := s.now()
		_, _ = s.store.Exec(`INSERT INTO service_preferences(user_id, value_json, revision, updated_at) VALUES (?, ?, 1, ?) ON CONFLICT(user_id) DO NOTHING`,
			sess.UserID, string(defBytes), formatSQLTime(now))
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("ETag", `"1"`)
		writeJSON(w, http.StatusOK, map[string]any{
			"value":      def,
			"revision":   1,
			"updated_at": now.Format(time.RFC3339),
		})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query preferences failed", true)
		return
	}
	var parsed prefPayload
	if err := json.Unmarshal([]byte(valJSON), &parsed); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "decode preferences failed", false)
		return
	}
	uTime, _ := time.Parse(time.RFC3339Nano, updated)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", fmt.Sprintf(`"%d"`, rev))
	writeJSON(w, http.StatusOK, map[string]any{
		"value":      parsed,
		"revision":   rev,
		"updated_at": uTime.Format(time.RFC3339),
	})
}

func (s *Server) handlePutPreferences(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	expectedRev, err := parseIfMatchRevision(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	var req prefPayload
	if err := decodeStrictJSON(raw, &req); err != nil || !validPreferences(req) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid preferences", false)
		return
	}
	now := s.now()
	valBytes, _ := json.Marshal(req)

	var curRev int64
	err = s.store.QueryRow(`SELECT revision FROM service_preferences WHERE user_id = ?`, sess.UserID).Scan(&curRev)
	if errors.Is(err, sql.ErrNoRows) {
		if expectedRev != 1 {
			writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
			return
		}
		res, insErr := s.store.Exec(`INSERT INTO service_preferences(user_id, value_json, revision, updated_at) VALUES (?, ?, 2, ?) ON CONFLICT(user_id) DO NOTHING`,
			sess.UserID, string(valBytes), formatSQLTime(now))
		if insErr != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "persist preferences failed", true)
			return
		}
		if n, _ := res.RowsAffected(); n != 1 {
			writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("ETag", `"2"`)
		writeJSON(w, http.StatusOK, map[string]any{"value": req, "revision": 2, "updated_at": now.Format(time.RFC3339)})
		return
	}
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query preferences failed", true)
		return
	}
	if curRev != expectedRev {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
		return
	}
	newRev := curRev + 1
	res, updErr := s.store.Exec(`UPDATE service_preferences SET value_json = ?, revision = ?, updated_at = ? WHERE user_id = ? AND revision = ?`,
		string(valBytes), newRev, formatSQLTime(now), sess.UserID, expectedRev)
	if updErr != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "update preferences failed", true)
		return
	}
	if n, _ := res.RowsAffected(); n != 1 {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", fmt.Sprintf(`"%d"`, newRev))
	writeJSON(w, http.StatusOK, map[string]any{"value": req, "revision": newRev, "updated_at": now.Format(time.RFC3339)})
}

func (s *Server) handleRegisterPush(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	targetDevice := r.PathValue("device_id")
	if targetDevice != sess.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "push registration restricted to current owned device", false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	var req struct {
		Provider    string `json:"provider"`
		Token       string `json:"token"`
		Consent     bool   `json:"consent"`
		ConsentedAt string `json:"consented_at"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || !req.Consent || !isValidPushToken(req.Provider, req.Token) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid push registration", false)
		return
	}
	if !validConsentedAt(req.ConsentedAt, s.now()) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid consented_at", false)
		return
	}

	reqDigest := nostrauth.SHA256Bytes(raw)
	hit, status, cached, idemErr := s.checkServiceIdempotency(sess.UserID, sess.DeviceID, "registerPush", idemKey, reqDigest)
	if idemErr != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
		return
	}
	if hit {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(cached)
		return
	}

	subID := uuid.NewString()
	now := s.now()
	exp := now.Add(30 * 24 * time.Hour)
	tokenCipher, err := nostrauth.SealGCM(s.cfg.AtRestMasterKey, []byte("push:"+sess.UserID+":"+sess.DeviceID+":"+req.Provider), []byte(req.Token))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "encrypt push token failed", true)
		return
	}
	_, err = s.store.Exec(`
		INSERT INTO service_push_subscriptions(subscription_id, user_id, device_id, provider, token_cipher, consented_at, created_at, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(user_id, device_id, provider) DO UPDATE SET
			subscription_id = excluded.subscription_id,
			token_cipher = excluded.token_cipher,
			consented_at = excluded.consented_at,
			created_at = excluded.created_at,
			expires_at = excluded.expires_at`,
		subID, sess.UserID, sess.DeviceID, req.Provider, tokenCipher, req.ConsentedAt, formatSQLTime(now), formatSQLTime(exp))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "persist push failed", true)
		return
	}

	respBytes, _ := json.Marshal(map[string]any{
		"subscription_id": subID,
		"expires_at":      exp.Format(time.RFC3339),
	})
	_ = s.storeServiceIdempotency(sess.UserID, sess.DeviceID, "registerPush", idemKey, reqDigest, http.StatusCreated, respBytes)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(respBytes)
}

func (s *Server) handleDeletePush(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	targetDevice := r.PathValue("device_id")
	if targetDevice != sess.DeviceID {
		writeError(w, http.StatusForbidden, "forbidden", "device mismatch", false)
		return
	}
	if _, err := s.store.Exec(`DELETE FROM service_push_subscriptions WHERE user_id = ? AND device_id = ?`, sess.UserID, targetDevice); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "delete push failed", true)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// dispatchWakePushForPubKeys sends strictly wake-only notifications (zero message plaintext, zero sender identity)
// to all active push subscriptions registered for the given Nostr public keys via FCM HTTP v1 / APNs HTTP/2.
func (s *Server) dispatchWakePushForPubKeys(pubKeys []string, wakeReason string) int {
	if s.cfg.FCMEndpoint == "" && s.cfg.APNsEndpoint == "" {
		return 0
	}
	if wakeReason != "call" {
		wakeReason = "sync"
	}
	nowStr := formatSQLTime(s.now())
	dispatched := 0
	seen := map[string]struct{}{}
	for _, rawPK := range pubKeys {
		pk := strings.ToLower(strings.TrimSpace(rawPK))
		if !reHex64.MatchString(pk) {
			continue
		}
		if _, dup := seen[pk]; dup {
			continue
		}
		seen[pk] = struct{}{}
		rows, err := s.store.Query(`
			SELECT ps.user_id, ps.device_id, ps.provider, ps.token_cipher
			FROM service_push_subscriptions ps
			JOIN service_users u ON u.user_id = ps.user_id
			JOIN service_devices d ON d.user_id = ps.user_id AND d.device_id = ps.device_id
			WHERE u.nostr_public_key = ? AND u.disabled_at IS NULL AND d.revoked_at IS NULL AND ps.expires_at > ?`,
			pk, nowStr,
		)
		if err != nil {
			continue
		}
		type subRow struct {
			userID   string
			deviceID string
			provider string
			cipher   []byte
		}
		var subs []subRow
		for rows.Next() {
			var sr subRow
			if rows.Scan(&sr.userID, &sr.deviceID, &sr.provider, &sr.cipher) == nil {
				subs = append(subs, sr)
			}
		}
		_ = rows.Close()

		for _, sr := range subs {
			aad := []byte("push:" + sr.userID + ":" + sr.deviceID + ":" + sr.provider)
			tokenBytes, err := nostrauth.OpenGCM(s.cfg.AtRestMasterKey, aad, sr.cipher)
			if err != nil {
				continue
			}
			token := string(tokenBytes)
			clear(tokenBytes)
			switch sr.provider {
			case "fcm":
				if s.cfg.FCMEndpoint == "" || !isValidPushToken("fcm", token) {
					continue
				}
				body, _ := json.Marshal(map[string]any{
					"message": map[string]any{
						"token": token,
						"data": map[string]string{
							"wake":   "1",
							"reason": wakeReason,
						},
						"android": map[string]string{
							"priority": "high",
						},
					},
				})
				ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
				req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.cfg.FCMEndpoint, bytes.NewReader(body))
				if err != nil {
					cancel()
					continue
				}
				req.Header.Set("Content-Type", "application/json")
				if s.cfg.FCMBearerToken != "" {
					req.Header.Set("Authorization", "Bearer "+s.cfg.FCMBearerToken)
				}
				if resp, err := s.httpClient.Do(req); err == nil {
					_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxUpstreamBodyBytes))
					_ = resp.Body.Close()
					if resp.StatusCode >= 200 && resp.StatusCode < 300 {
						dispatched++
					}
				}
				cancel()
				clear(body)
			case "apns":
				if s.cfg.APNsEndpoint == "" || !isValidPushToken("apns", token) {
					continue
				}
				url := strings.TrimRight(s.cfg.APNsEndpoint, "/") + "/3/device/" + token
				body, _ := json.Marshal(map[string]any{
					"aps": map[string]any{
						"content-available": 1,
					},
					"wake":   1,
					"reason": wakeReason,
				})
				ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
				req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
				if err != nil {
					cancel()
					continue
				}
				req.Header.Set("Content-Type", "application/json")
				req.Header.Set("apns-push-type", "background")
				req.Header.Set("apns-priority", "5")
				if s.cfg.APNsTopic != "" {
					req.Header.Set("apns-topic", s.cfg.APNsTopic)
				}
				if s.cfg.APNsAuthToken != "" {
					req.Header.Set("authorization", "bearer "+s.cfg.APNsAuthToken)
				}
				if resp, err := s.httpClient.Do(req); err == nil {
					_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxUpstreamBodyBytes))
					_ = resp.Body.Close()
					if resp.StatusCode >= 200 && resp.StatusCode < 300 {
						dispatched++
					}
				}
				cancel()
				clear(body)
			}
		}
	}
	return dispatched
}

func (s *Server) isUserDisabled(pubKey string) (bool, error) {
	var disabledCount int
	if err := s.store.QueryRow(
		`SELECT COUNT(*) FROM service_users WHERE nostr_public_key = ? AND disabled_at IS NOT NULL`,
		strings.ToLower(strings.TrimSpace(pubKey)),
	).Scan(&disabledCount); err != nil {
		return true, err
	}
	return disabledCount > 0, nil
}

func (s *Server) handleWakePush(w http.ResponseWriter, r *http.Request) {
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, raw, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	if err := s.recordCallAuthReplay(ev, "wakePush"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}
	disabled, err := s.isUserDisabled(ev.PubKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "check account status failed", true)
		return
	}
	if disabled {
		writeError(w, http.StatusForbidden, "forbidden", "account is disabled", false)
		return
	}
	var req struct {
		Recipients []string `json:"recipients"`
		Reason     string   `json:"reason,omitempty"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || len(req.Recipients) < 1 || len(req.Recipients) > 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "recipients must be 1..32 hex pubkeys", false)
		return
	}
	cleanReason := strings.TrimSpace(req.Reason)
	if cleanReason != "" && cleanReason != "sync" && cleanReason != "call" {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid wake reason", false)
		return
	}
	for _, pk := range req.Recipients {
		if !reHex64.MatchString(strings.ToLower(strings.TrimSpace(pk))) {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid recipient pubkey", false)
			return
		}
	}
	n := s.dispatchWakePushForPubKeys(req.Recipients, cleanReason)
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusAccepted, map[string]any{
		"dispatched": n,
	})
}

func (s *Server) handleDiagnostics(w http.ResponseWriter, r *http.Request) {
	sess, err := s.requireBearerSession(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid session", false)
		return
	}
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxDiagnosticsBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	type diagCounters struct {
		SyncFailures      *int `json:"sync_failures,omitempty"`
		MeshDisconnects   *int `json:"mesh_disconnects,omitempty"`
		OutboxExpirations *int `json:"outbox_expirations,omitempty"`
		CallReconnects    *int `json:"call_reconnects,omitempty"`
	}
	var req struct {
		Consent     bool         `json:"consent"`
		ConsentedAt string       `json:"consented_at"`
		Platform    string       `json:"platform"`
		AppVersion  string       `json:"app_version"`
		Counters    diagCounters `json:"counters"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || !req.Consent {
		writeError(w, http.StatusBadRequest, "invalid_request", "diagnostics rejected (strict allowlist)", false)
		return
	}
	if !validConsentedAt(req.ConsentedAt, s.now()) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid consented_at", false)
		return
	}
	if req.Platform != "ios" && req.Platform != "android" && req.Platform != "web" && req.Platform != "desktop" {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid platform", false)
		return
	}
	if len(strings.TrimSpace(req.AppVersion)) < 1 || len(req.AppVersion) > 40 || hasControlChars(req.AppVersion) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid app_version", false)
		return
	}
	for _, v := range []*int{req.Counters.SyncFailures, req.Counters.MeshDisconnects, req.Counters.OutboxExpirations, req.Counters.CallReconnects} {
		if v != nil && (*v < 0 || *v > 1_000_000) {
			writeError(w, http.StatusBadRequest, "invalid_request", "counter out of bounds", false)
			return
		}
	}

	reqDigest := nostrauth.SHA256Bytes(raw)
	hit, status, cached, idemErr := s.checkServiceIdempotency(sess.UserID, sess.DeviceID, "submitDiagnostics", idemKey, reqDigest)
	if idemErr != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
		return
	}
	if hit {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(cached)
		return
	}

	diagID := uuid.NewString()
	now := s.now()
	countersJSON, _ := json.Marshal(req.Counters)
	_, err = s.store.Exec(`
		INSERT INTO service_diagnostics(diagnostic_id, user_id, device_id, platform, app_version, counters_json, consented_at, received_at, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		diagID, sess.UserID, sess.DeviceID, req.Platform, strings.TrimSpace(req.AppVersion), string(countersJSON),
		req.ConsentedAt, formatSQLTime(now), formatSQLTime(now.Add(7*24*time.Hour)))
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "persist diagnostics failed", true)
		return
	}
	respBytes, _ := json.Marshal(map[string]string{"diagnostic_id": diagID})
	_ = s.storeServiceIdempotency(sess.UserID, sess.DeviceID, "submitDiagnostics", idemKey, reqDigest, http.StatusCreated, respBytes)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(respBytes)
}

// === Call Admission Endpoints (api/relaychat-calls.openapi.yaml) ===

// invokeLiveKitRoomService calls LiveKit's Twirp HTTP RoomService API using a short-lived
// HS256 roomAdmin JWT so removed/departing participants or ended calls are immediately enforced at the SFU.
func (s *Server) invokeLiveKitRoomService(roomID, method string, payload map[string]any) {
	base := strings.TrimRight(strings.TrimSpace(s.cfg.LiveKitAPIURL), "/")
	if base == "" {
		return
	}
	jwt, err := nostrauth.MintLiveKitAdminJWT(s.cfg.LiveKitAPIKey, s.cfg.LiveKitSecret, roomID, 30, s.now())
	if err != nil {
		return
	}
	body, _ := json.Marshal(payload)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/twirp/livekit.RoomService/"+method, bytes.NewReader(body))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+jwt)
	if resp, err := s.httpClient.Do(req); err == nil {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxUpstreamBodyBytes))
		_ = resp.Body.Close()
	}
}

func (s *Server) kickLiveKitParticipant(callID, participantID string) {
	s.invokeLiveKitRoomService(callID, "RemoveParticipant", map[string]any{
		"room":     callID,
		"identity": participantID,
	})
}

func (s *Server) deleteLiveKitRoom(callID string) {
	s.invokeLiveKitRoomService(callID, "DeleteRoom", map[string]any{
		"room": callID,
	})
}

func (s *Server) checkCallIdempotency(pubKey, op, idemKey string, reqDigest [32]byte) (bool, int, []byte, error) {
	var storedDigest, cipherBlob []byte
	var status int
	err := s.store.QueryRow(`
		SELECT request_digest, response_cipher, response_status
		FROM call_idempotency
		WHERE public_key = ? AND operation = ? AND idempotency_key = ? AND expires_at > ?`,
		pubKey, op, idemKey, formatSQLTime(s.now()),
	).Scan(&storedDigest, &cipherBlob, &status)
	if errors.Is(err, sql.ErrNoRows) {
		return false, 0, nil, nil
	}
	if err != nil {
		return false, 0, nil, err
	}
	if !hmac.Equal(storedDigest, reqDigest[:]) {
		return false, http.StatusConflict, nil, errors.New("idempotency_conflict")
	}
	aad := []byte("call-idem:" + pubKey + ":" + op + ":" + idemKey)
	plain, err := nostrauth.OpenGCM(s.cfg.AtRestMasterKey, aad, cipherBlob)
	if err != nil {
		return false, 0, nil, err
	}
	return true, status, plain, nil
}

func (s *Server) storeCallIdempotency(pubKey, op, idemKey string, reqDigest [32]byte, status int, respJSON []byte, ttl time.Duration) error {
	if ttl <= 0 || ttl > 8*time.Hour {
		ttl = 8 * time.Hour
	}
	aad := []byte("call-idem:" + pubKey + ":" + op + ":" + idemKey)
	cipherBlob, err := nostrauth.SealGCM(s.cfg.AtRestMasterKey, aad, respJSON)
	if err != nil {
		return err
	}
	now := s.now()
	_, err = s.store.Exec(`
		INSERT INTO call_idempotency(public_key, operation, idempotency_key, request_digest, response_cipher, response_status, created_at, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(public_key, operation, idempotency_key) DO UPDATE SET
			request_digest = excluded.request_digest,
			response_cipher = excluded.response_cipher,
			response_status = excluded.response_status,
			created_at = excluded.created_at,
			expires_at = excluded.expires_at`,
		pubKey, op, idemKey, reqDigest[:], cipherBlob, status, formatSQLTime(now), formatSQLTime(now.Add(ttl)))
	return err
}

func (s *Server) recordCallAuthReplay(ev *nostrauth.NostrEvent, op string) error {
	now := s.now()
	_, err := s.store.Exec(`
		INSERT INTO call_auth_replays(event_id, public_key, operation, applied_at, expires_at)
		VALUES (?, ?, ?, ?, ?)`,
		ev.ID, ev.PubKey, op, formatSQLTime(now), formatSQLTime(now.Add(5*time.Minute)))
	return err
}

func (s *Server) loadCallResponse(callID string) (map[string]any, int64, string, []byte, time.Time, error) {
	var owner, state, expStr string
	var rev, epoch int64
	var capDigest []byte
	err := s.store.QueryRow(`
		SELECT owner_public_key, state, revision, key_epoch, join_capability_digest, expires_at
		FROM call_sessions WHERE call_id = ?`, callID).
		Scan(&owner, &state, &rev, &epoch, &capDigest, &expStr)
	if err != nil {
		return nil, 0, "", nil, time.Time{}, err
	}
	expTime, _ := time.Parse(time.RFC3339Nano, expStr)
	rows, err := s.store.Query(`SELECT public_key FROM call_allowlist WHERE call_id = ? AND revoked_at IS NULL AND public_key <> ? ORDER BY public_key ASC`, callID, owner)
	if err != nil {
		return nil, 0, "", nil, time.Time{}, err
	}
	defer rows.Close()
	invitees := make([]string, 0)
	for rows.Next() {
		var pk string
		if rows.Scan(&pk) == nil {
			invitees = append(invitees, pk)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, 0, "", nil, time.Time{}, err
	}
	if len(invitees) == 0 {
		invitees = append(invitees, owner)
	}
	return map[string]any{
		"call_id":             callID,
		"owner_public_key":    owner,
		"invitees":            invitees,
		"state":               state,
		"revision":            rev,
		"key_epoch":           epoch,
		"expires_at":          expTime.Format(time.RFC3339),
		"media_e2ee_required": true,
	}, rev, owner, capDigest, expTime, nil
}

func (s *Server) handleCreateCall(w http.ResponseWriter, r *http.Request) {
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, raw, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	reqDigest := nostrauth.SHA256Bytes(raw)
	hit, status, cached, idemErr := s.checkCallIdempotency(ev.PubKey, "createCall", idemKey, reqDigest)
	if idemErr != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
		return
	}
	if hit {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("ETag", `"1"`)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(cached)
		return
	}
	if err := s.recordCallAuthReplay(ev, "createCall"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}
	disabled, err := s.isUserDisabled(ev.PubKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "check account status failed", true)
		return
	}
	if disabled {
		writeError(w, http.StatusForbidden, "forbidden", "account is disabled", false)
		return
	}

	var req struct {
		ClientCallID         string   `json:"client_call_id"`
		Invitees             []string `json:"invitees"`
		JoinCapabilityDigest string   `json:"join_capability_digest"`
		Video                bool     `json:"video"`
		MediaE2EERequired    bool     `json:"media_e2ee_required"`
		ExpiresIn            *int     `json:"expires_in,omitempty"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || !req.MediaE2EERequired {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid create call payload", false)
		return
	}
	if _, err := uuid.Parse(req.ClientCallID); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid client_call_id", false)
		return
	}
	if len(req.Invitees) < 1 || len(req.Invitees) > 31 {
		writeError(w, http.StatusBadRequest, "invalid_request", "invitees must be 1..31", false)
		return
	}
	capDigestBytes, err := hex.DecodeString(strings.ToLower(req.JoinCapabilityDigest))
	if err != nil || len(capDigestBytes) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid join_capability_digest", false)
		return
	}
	ttlSecs := 3600
	if req.ExpiresIn != nil {
		if *req.ExpiresIn < 60 || *req.ExpiresIn > 28800 {
			writeError(w, http.StatusBadRequest, "invalid_request", "expires_in out of range", false)
			return
		}
		ttlSecs = *req.ExpiresIn
	}
	seenInvitees := map[string]struct{}{}
	cleanInvitees := make([]string, 0, len(req.Invitees))
	for _, inv := range req.Invitees {
		norm := strings.ToLower(strings.TrimSpace(inv))
		if !reHex64.MatchString(norm) {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid invitee pubkey", false)
			return
		}
		if _, dup := seenInvitees[norm]; dup {
			writeError(w, http.StatusBadRequest, "invalid_request", "duplicate invitee", false)
			return
		}
		seenInvitees[norm] = struct{}{}
		cleanInvitees = append(cleanInvitees, norm)
	}

	callID := uuid.NewString()
	now := s.now()
	exp := now.Add(time.Duration(ttlSecs) * time.Second)
	videoInt := 0
	if req.Video {
		videoInt = 1
	}

	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()

	var activeCalls int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM call_sessions WHERE owner_public_key = ? AND state <> 'ended' AND expires_at > ?`,
		ev.PubKey, formatSQLTime(now)).Scan(&activeCalls); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "count active calls failed", true)
		return
	}
	if activeCalls >= maxActiveCallsPerOwner {
		writeError(w, http.StatusConflict, "capacity_exceeded", "maximum active calls per owner reached", false)
		return
	}

	if _, err := tx.Exec(`
		INSERT INTO call_sessions(
			call_id, owner_public_key, client_call_id, join_capability_digest, video,
			media_e2ee_required, state, revision, key_epoch, created_at, expires_at
		) VALUES (?, ?, ?, ?, ?, 1, 'inviting', 1, 1, ?, ?)`,
		callID, ev.PubKey, req.ClientCallID, capDigestBytes, videoInt,
		formatSQLTime(now), formatSQLTime(exp),
	); err != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", "duplicate client_call_id", false)
		return
	}
	// Owner + invitees in allowlist so FK on call_participants(call_id, public_key) succeeds cleanly
	if _, err := tx.Exec(`INSERT INTO call_allowlist(call_id, public_key) VALUES (?, ?) ON CONFLICT(call_id, public_key) DO NOTHING`, callID, ev.PubKey); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "insert call allowlist owner failed", true)
		return
	}
	for _, inv := range cleanInvitees {
		if _, err := tx.Exec(`INSERT INTO call_allowlist(call_id, public_key) VALUES (?, ?) ON CONFLICT(call_id, public_key) DO NOTHING`, callID, inv); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "insert call allowlist invitee failed", true)
			return
		}
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}

	// Best-effort wake-only push notification for invited mobile devices
	s.dispatchWakePushForPubKeys(cleanInvitees, "call")

	respObj, _, _, _, _, err := s.loadCallResponse(callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "load call failed", true)
		return
	}
	respBytes, _ := json.Marshal(respObj)
	_ = s.storeCallIdempotency(ev.PubKey, "createCall", idemKey, reqDigest, http.StatusCreated, respBytes, time.Duration(ttlSecs)*time.Second)

	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", `"1"`)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(respBytes)
}

func (s *Server) handleGetCall(w http.ResponseWriter, r *http.Request) {
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, nil, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	callID := r.PathValue("call_id")
	if _, err := uuid.Parse(callID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call unavailable", false)
		return
	}
	respObj, rev, owner, _, expTime, err := s.loadCallResponse(callID)
	if err != nil || !expTime.After(s.now()) {
		writeError(w, http.StatusNotFound, "not_found", "call unavailable", false)
		return
	}
	if ev.PubKey != owner {
		var allowed int
		if err := s.store.QueryRow(`SELECT 1 FROM call_allowlist WHERE call_id = ? AND public_key = ? AND revoked_at IS NULL`, callID, ev.PubKey).Scan(&allowed); err != nil {
			writeError(w, http.StatusNotFound, "not_found", "call unavailable", false)
			return
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", fmt.Sprintf(`"%d"`, rev))
	writeJSON(w, http.StatusOK, respObj)
}

func (s *Server) handleUpdateCall(w http.ResponseWriter, r *http.Request) {
	expectedRev, err := parseIfMatchRevision(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, raw, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	if err := s.recordCallAuthReplay(ev, "updateCall"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}

	var req struct {
		Invitees             []string `json:"invitees"`
		JoinCapabilityDigest string   `json:"join_capability_digest"`
		KeyEpoch             int64    `json:"key_epoch"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || len(req.Invitees) < 1 || len(req.Invitees) > 31 || req.KeyEpoch < 2 {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid update call payload", false)
		return
	}
	capDigestBytes, err := hex.DecodeString(strings.ToLower(req.JoinCapabilityDigest))
	if err != nil || len(capDigestBytes) != 32 {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid join_capability_digest", false)
		return
	}

	callID := r.PathValue("call_id")
	if _, err := uuid.Parse(callID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	var owner, state, expStr string
	var curRev, curEpoch int64
	if err := s.store.QueryRow(`SELECT owner_public_key, state, revision, key_epoch, expires_at FROM call_sessions WHERE call_id = ?`, callID).
		Scan(&owner, &state, &curRev, &curEpoch, &expStr); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	if expTime, err := time.Parse(time.RFC3339Nano, expStr); err != nil || !expTime.After(s.now()) {
		writeError(w, http.StatusNotFound, "not_found", "call expired", false)
		return
	}
	if ev.PubKey != owner {
		writeError(w, http.StatusForbidden, "forbidden", "only call owner can update membership", false)
		return
	}
	if state == "ended" {
		writeError(w, http.StatusConflict, "invalid_request", "call already ended", false)
		return
	}
	if curRev != expectedRev {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
		return
	}
	if req.KeyEpoch <= curEpoch || req.KeyEpoch > curEpoch+1024 {
		writeError(w, http.StatusBadRequest, "invalid_request", "key_epoch must strictly increase within bounded window", false)
		return
	}

	seenInvitees := map[string]struct{}{}
	newSet := map[string]bool{owner: true}
	for _, inv := range req.Invitees {
		norm := strings.ToLower(strings.TrimSpace(inv))
		if !reHex64.MatchString(norm) {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid invitee pubkey", false)
			return
		}
		if _, dup := seenInvitees[norm]; dup {
			writeError(w, http.StatusBadRequest, "invalid_request", "duplicate invitee", false)
			return
		}
		seenInvitees[norm] = struct{}{}
		newSet[norm] = true
	}

	existingActive := map[string]bool{}
	if aRows, err := s.store.Query(`SELECT public_key FROM call_allowlist WHERE call_id = ? AND revoked_at IS NULL`, callID); err == nil {
		for aRows.Next() {
			var pk string
			if aRows.Scan(&pk) == nil {
				existingActive[strings.ToLower(pk)] = true
			}
		}
		_ = aRows.Close()
	}
	var newlyInvited []string
	for pk := range seenInvitees {
		if pk != owner && !existingActive[pk] {
			newlyInvited = append(newlyInvited, pk)
		}
	}

	// Capture active participant_ids that are about to be evicted so we can kick them from LiveKit SFU
	var evictedParticipants []string
	if pRows, err := s.store.Query(`SELECT participant_id, public_key FROM call_participants WHERE call_id = ? AND disconnected_at IS NULL`, callID); err == nil {
		for pRows.Next() {
			var pid, pk string
			if pRows.Scan(&pid, &pk) == nil && !newSet[strings.ToLower(pk)] {
				evictedParticipants = append(evictedParticipants, pid)
			}
		}
		_ = pRows.Close()
	}

	nowStr := formatSQLTime(s.now())
	newRev := curRev + 1
	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()

	updRes, err := tx.Exec(`UPDATE call_sessions SET join_capability_digest = ?, key_epoch = ?, revision = ? WHERE call_id = ? AND revision = ? AND state <> 'ended'`,
		capDigestBytes, req.KeyEpoch, newRev, callID, expectedRev)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "update call failed", true)
		return
	}
	if n, _ := updRes.RowsAffected(); n != 1 {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "revision mismatch", false)
		return
	}
	// Revoke all non-owner first, then un-revoke / insert current invitees, and disconnect removed participants
	if _, err := tx.Exec(`UPDATE call_allowlist SET revoked_at = ? WHERE call_id = ? AND public_key <> ?`, nowStr, callID, owner); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "revoke allowlist failed", true)
		return
	}
	for pk := range newSet {
		if _, err := tx.Exec(`
			INSERT INTO call_allowlist(call_id, public_key, revoked_at) VALUES (?, ?, NULL)
			ON CONFLICT(call_id, public_key) DO UPDATE SET revoked_at = NULL`, callID, pk); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "update allowlist failed", true)
			return
		}
	}
	if _, err := tx.Exec(`
		UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?)
		WHERE call_id = ? AND public_key IN (SELECT public_key FROM call_allowlist WHERE call_id = ? AND revoked_at IS NOT NULL)`,
		nowStr, callID, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "disconnect removed participants failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}

	for _, pid := range evictedParticipants {
		s.kickLiveKitParticipant(callID, pid)
	}
	if len(newlyInvited) > 0 {
		s.dispatchWakePushForPubKeys(newlyInvited, "call")
	}

	respObj, _, _, _, _, err := s.loadCallResponse(callID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "load call failed", true)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("ETag", fmt.Sprintf(`"%d"`, newRev))
	writeJSON(w, http.StatusOK, respObj)
}

func (s *Server) handleEndCall(w http.ResponseWriter, r *http.Request) {
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, nil, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	if err := s.recordCallAuthReplay(ev, "endCall"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}
	callID := r.PathValue("call_id")
	if _, err := uuid.Parse(callID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	var owner string
	if err := s.store.QueryRow(`SELECT owner_public_key FROM call_sessions WHERE call_id = ?`, callID).Scan(&owner); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	if ev.PubKey != owner {
		writeError(w, http.StatusForbidden, "forbidden", "owner only", false)
		return
	}
	nowStr := formatSQLTime(s.now())
	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`UPDATE call_sessions SET state = 'ended', revision = revision + 1 WHERE call_id = ? AND state <> 'ended'`, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "end call failed", true)
		return
	}
	if _, err := tx.Exec(`UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?) WHERE call_id = ?`, nowStr, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "disconnect call participants failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit end call failed", true)
		return
	}
	s.deleteLiveKitRoom(callID)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleJoinCall(w http.ResponseWriter, r *http.Request) {
	idemKey, err := requireIdempotencyKey(r)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", err.Error(), false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxJSONBodyBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, raw, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	callID := r.PathValue("call_id")
	if _, err := uuid.Parse(callID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	respObj, curRev, owner, capDigest, expTime, err := s.loadCallResponse(callID)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "call not found", false)
		return
	}
	now := s.now()
	if respObj["state"] == "ended" || !expTime.After(now) {
		writeError(w, http.StatusNotFound, "not_found", "call ended or expired", false)
		return
	}
	if ev.PubKey != owner {
		var allowed int
		if err := s.store.QueryRow(`SELECT 1 FROM call_allowlist WHERE call_id = ? AND public_key = ? AND revoked_at IS NULL`, callID, ev.PubKey).Scan(&allowed); err != nil {
			writeError(w, http.StatusForbidden, "forbidden", "pubkey not admitted to call", false)
			return
		}
	}

	reqDigest := nostrauth.SHA256Bytes(raw)
	joinIdemOp := fmt.Sprintf("joinCall:%s:%d", callID, curRev)
	hit, status, cached, idemErr := s.checkCallIdempotency(ev.PubKey, joinIdemOp, idemKey, reqDigest)
	if idemErr != nil {
		writeError(w, http.StatusConflict, "idempotency_conflict", idemErr.Error(), false)
		return
	}
	if hit {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write(cached)
		return
	}
	if err := s.recordCallAuthReplay(ev, "joinCall"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}
	disabled, err := s.isUserDisabled(ev.PubKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "check account status failed", true)
		return
	}
	if disabled {
		writeError(w, http.StatusForbidden, "forbidden", "account is disabled", false)
		return
	}

	var req struct {
		ParticipantID        string `json:"participant_id"`
		InvitationCapability string `json:"invitation_capability"`
		ExpectedRevision     int64  `json:"expected_revision"`
		MediaE2EESupported   bool   `json:"media_e2ee_supported"`
	}
	if err := decodeStrictJSON(raw, &req); err != nil || !req.MediaE2EESupported || !reCap43.MatchString(req.InvitationCapability) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid join request", false)
		return
	}
	if _, err := uuid.Parse(req.ParticipantID); err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid participant_id", false)
		return
	}
	providedDigest := sha256.Sum256([]byte(req.InvitationCapability))
	if !hmac.Equal(providedDigest[:], capDigest) {
		writeError(w, http.StatusForbidden, "forbidden", "invalid invitation_capability", false)
		return
	}
	if req.ExpectedRevision != curRev {
		writeError(w, http.StatusPreconditionFailed, "stale_revision", "expected_revision mismatch", false)
		return
	}

	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()

	// Bind participant_id to proof pubkey; reject another identity claiming it
	var existingPub string
	err = tx.QueryRow(`SELECT public_key FROM call_participants WHERE call_id = ? AND participant_id = ?`, callID, req.ParticipantID).Scan(&existingPub)
	if err == nil && existingPub != ev.PubKey {
		writeError(w, http.StatusForbidden, "forbidden", "participant_id already bound to another identity", false)
		return
	} else if err != nil && !errors.Is(err, sql.ErrNoRows) {
		writeError(w, http.StatusInternalServerError, "internal_error", "lookup participant failed", true)
		return
	}

	var activeCount int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM call_participants WHERE call_id = ? AND disconnected_at IS NULL AND participant_id <> ?`, callID, req.ParticipantID).Scan(&activeCount); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "count call participants failed", true)
		return
	}
	if activeCount >= 32 {
		writeError(w, http.StatusConflict, "capacity_exceeded", "maximum 32 active call participants", false)
		return
	}

	nowStr := formatSQLTime(now)
	_, err = tx.Exec(`
		INSERT INTO call_participants(call_id, participant_id, public_key, joined_at, disconnected_at)
		VALUES (?, ?, ?, ?, NULL)
		ON CONFLICT(call_id, participant_id) DO UPDATE SET disconnected_at = NULL`,
		callID, req.ParticipantID, ev.PubKey, nowStr)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "record participant failed", true)
		return
	}
	if _, err := tx.Exec(`UPDATE call_sessions SET state = 'active' WHERE call_id = ? AND state = 'inviting'`, callID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "activate call failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit failed", true)
		return
	}

	keyEpoch := respObj["key_epoch"].(int64)
	jwt, err := nostrauth.MintLiveKitJWT(s.cfg.LiveKitAPIKey, s.cfg.LiveKitSecret, callID, req.ParticipantID, 60, now)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "unavailable", "mint SFU grant failed", true)
		return
	}

	grant := map[string]any{
		"participant_id":      req.ParticipantID,
		"sfu_url":             s.cfg.SFUURL,
		"jwt":                 jwt,
		"expires_in":          60,
		"key_epoch":           keyEpoch,
		"media_e2ee_required": true,
	}
	grantBytes, _ := json.Marshal(grant)
	_ = s.storeCallIdempotency(ev.PubKey, joinIdemOp, idemKey, reqDigest, http.StatusOK, grantBytes, 55*time.Second)

	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(grantBytes)
}

func (s *Server) handleLeaveCall(w http.ResponseWriter, r *http.Request) {
	ev, err := nostrauth.VerifyNIP98(r.Header.Get("Authorization"), s.exactURL(r), r.Method, nil, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid NIP-98 proof", false)
		return
	}
	if err := s.recordCallAuthReplay(ev, "leaveCall"); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed NIP-98 event", false)
		return
	}
	callID := r.PathValue("call_id")
	partID := r.PathValue("participant_id")
	if _, err := uuid.Parse(callID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "participant not found", false)
		return
	}
	if _, err := uuid.Parse(partID); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "participant not found", false)
		return
	}
	var boundPub string
	if err := s.store.QueryRow(`SELECT public_key FROM call_participants WHERE call_id = ? AND participant_id = ?`, callID, partID).Scan(&boundPub); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "participant not found", false)
		return
	}
	if boundPub != ev.PubKey {
		writeError(w, http.StatusForbidden, "forbidden", "identity mismatch", false)
		return
	}
	if _, err := s.store.Exec(`UPDATE call_participants SET disconnected_at = COALESCE(disconnected_at, ?) WHERE call_id = ? AND participant_id = ?`,
		formatSQLTime(s.now()), callID, partID); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "leave call update failed", true)
		return
	}
	s.kickLiveKitParticipant(callID, partID)
	w.WriteHeader(http.StatusNoContent)
}

// === Blossom Ciphertext Media Endpoints (BUD-01 / BUD-02 / BUD-06 / BUD-11) ===

func (s *Server) blobFilePath(shaHex string) (string, error) {
	if !reHex64.MatchString(shaHex) {
		return "", errors.New("invalid blob sha256")
	}
	cleanBase := filepath.Clean(s.cfg.BlobDir)
	full := filepath.Join(cleanBase, shaHex)
	rel, err := filepath.Rel(cleanBase, full)
	if err != nil || rel != shaHex || strings.Contains(rel, "..") {
		return "", errors.New("blob path escaped BlobDir")
	}
	return full, nil
}

func (s *Server) handleBlossomPreflight(w http.ResponseWriter, r *http.Request) {
	xSha := strings.ToLower(strings.TrimSpace(r.Header.Get("X-SHA-256")))
	if !reHex64.MatchString(xSha) {
		w.Header().Set("X-Reason", "Missing or invalid X-SHA-256")
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if clStr := strings.TrimSpace(r.Header.Get("X-Content-Length")); clStr != "" {
		cl, err := strconv.ParseInt(clStr, 10, 64)
		if err != nil || cl <= 0 {
			w.Header().Set("X-Reason", "Invalid X-Content-Length")
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if cl > MaxBlossomBlobBytes {
			w.Header().Set("X-Reason", "Oversized X-Content-Length")
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			return
		}
	}
	if _, err := nostrauth.VerifyBUD11(r.Header.Get("Authorization"), "upload", s.serverOrigin(r), xSha, s.now()); err != nil {
		w.Header().Set("X-Reason", "Unauthorized BUD-11 proof")
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	w.WriteHeader(http.StatusOK)
}

func (s *Server) handleBlossomUpload(w http.ResponseWriter, r *http.Request) {
	pathSHA := strings.ToLower(strings.TrimSpace(r.PathValue("sha256")))
	if idx := strings.IndexByte(pathSHA, '.'); idx != -1 {
		pathSHA = pathSHA[:idx]
	}
	if pathSHA != "" && !reHex64.MatchString(pathSHA) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid sha256 path parameter", false)
		return
	}
	xHeader := strings.ToLower(strings.TrimSpace(r.Header.Get("X-SHA-256")))
	if pathSHA != "" && xHeader != "" && pathSHA != xHeader {
		writeError(w, http.StatusBadRequest, "invalid_request", "path sha256 does not match X-SHA-256", false)
		return
	}
	expectedHeaderSHA := xHeader
	if expectedHeaderSHA == "" {
		expectedHeaderSHA = pathSHA
	}
	if r.ContentLength > MaxBlossomBlobBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "payload_too_large", "Content-Length exceeds maximum blob size", false)
		return
	}
	if xCL := strings.TrimSpace(r.Header.Get("X-Content-Length")); xCL != "" {
		cl, err := strconv.ParseInt(xCL, 10, 64)
		if err != nil || cl <= 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid X-Content-Length", false)
			return
		}
		if cl > MaxBlossomBlobBytes {
			writeError(w, http.StatusRequestEntityTooLarge, "payload_too_large", "X-Content-Length exceeds maximum blob size", false)
			return
		}
	}
	ev, err := nostrauth.VerifyBUD11(r.Header.Get("Authorization"), "upload", s.serverOrigin(r), expectedHeaderSHA, s.now())
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid BUD-11 upload authorization", false)
		return
	}
	disabled, err := s.isUserDisabled(ev.PubKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "check account status failed", true)
		return
	}
	if disabled {
		writeError(w, http.StatusForbidden, "forbidden", "account is disabled", false)
		return
	}
	raw, codeStatus, codeName, err := readBoundedBody(r, MaxBlossomBlobBytes)
	if err != nil {
		writeError(w, codeStatus, codeName, err.Error(), false)
		return
	}
	if len(raw) == 0 {
		writeError(w, http.StatusBadRequest, "invalid_request", "empty blob", false)
		return
	}
	actualSHA := nostrauth.SHA256Hex(raw)
	if (xHeader != "" && actualSHA != xHeader) || (pathSHA != "" && actualSHA != pathSHA) {
		writeError(w, http.StatusBadRequest, "invalid_request", "SHA-256 mismatch with uploaded ciphertext", false)
		return
	}
	// Verify BUD-11 `x` tag matches actualSHA as well
	if _, err := nostrauth.VerifyBUD11(r.Header.Get("Authorization"), "upload", s.serverOrigin(r), actualSHA, s.now()); err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "BUD-11 x tag does not match uploaded blob SHA-256", false)
		return
	}

	dest, err := s.blobFilePath(actualSHA)
	if err != nil {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid blob sha256", false)
		return
	}
	tmpFile, err := os.CreateTemp(s.cfg.BlobDir, ".upload-*")
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "stage blob failed", true)
		return
	}
	tmpName := tmpFile.Name()
	if _, err := tmpFile.Write(raw); err != nil {
		_ = tmpFile.Close()
		_ = os.Remove(tmpName)
		writeError(w, http.StatusInternalServerError, "internal_error", "write blob failed", true)
		return
	}
	if err := tmpFile.Chmod(0o600); err != nil {
		_ = tmpFile.Close()
		_ = os.Remove(tmpName)
		writeError(w, http.StatusInternalServerError, "internal_error", "chmod blob failed", true)
		return
	}
	if err := tmpFile.Close(); err != nil {
		_ = os.Remove(tmpName)
		writeError(w, http.StatusInternalServerError, "internal_error", "close blob failed", true)
		return
	}
	uploadedUnix := s.now().Unix()
	mime := strings.TrimSpace(r.Header.Get("Content-Type"))
	if mime == "" || len(mime) > 128 || hasControlChars(mime) {
		mime = "application/octet-stream"
	}

	s.blobMu.Lock()
	_, existedBefore := os.Lstat(dest)
	if err := os.Rename(tmpName, dest); err != nil {
		s.blobMu.Unlock()
		_ = os.Remove(tmpName)
		writeError(w, http.StatusInternalServerError, "internal_error", "commit blob failed", true)
		return
	}
	tx, err := s.store.Begin()
	if err != nil {
		if existedBefore != nil {
			_ = os.Remove(dest)
		}
		s.blobMu.Unlock()
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	if _, err := tx.Exec(`
		INSERT INTO blossom_blobs(sha256, uploader_pubkey, size_bytes, mime_type, uploaded_unix)
		VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(sha256) DO NOTHING`,
		actualSHA, ev.PubKey, len(raw), mime, uploadedUnix); err != nil {
		_ = tx.Rollback()
		if existedBefore != nil {
			_ = os.Remove(dest)
		}
		s.blobMu.Unlock()
		writeError(w, http.StatusInternalServerError, "internal_error", "record blob metadata failed", true)
		return
	}
	if _, err := tx.Exec(`
		INSERT INTO blossom_blob_owners(sha256, uploader_pubkey, uploaded_unix)
		VALUES (?, ?, ?)
		ON CONFLICT(sha256, uploader_pubkey) DO UPDATE SET uploaded_unix = excluded.uploaded_unix`,
		actualSHA, ev.PubKey, uploadedUnix); err != nil {
		_ = tx.Rollback()
		if existedBefore != nil {
			_ = os.Remove(dest)
		}
		s.blobMu.Unlock()
		writeError(w, http.StatusInternalServerError, "internal_error", "record blob owner failed", true)
		return
	}
	if err := tx.Commit(); err != nil {
		_ = tx.Rollback()
		if existedBefore != nil {
			_ = os.Remove(dest)
		}
		s.blobMu.Unlock()
		writeError(w, http.StatusInternalServerError, "internal_error", "commit blob metadata failed", true)
		return
	}
	s.blobMu.Unlock()

	blobURL := s.serverOrigin(r) + "/" + actualSHA
	writeJSON(w, http.StatusOK, map[string]any{
		"url":      blobURL,
		"sha256":   actualSHA,
		"size":     len(raw),
		"type":     "application/octet-stream",
		"uploaded": uploadedUnix,
	})
}

func (s *Server) handleBlossomGet(w http.ResponseWriter, r *http.Request) {
	rawParam := strings.ToLower(strings.TrimSpace(r.PathValue("sha256")))
	// Support optional file extension per BUD-01 (`/<sha256>.bin`)
	if idx := strings.IndexByte(rawParam, '.'); idx != -1 {
		rawParam = rawParam[:idx]
	}
	if !reHex64.MatchString(rawParam) {
		writeError(w, http.StatusNotFound, "not_found", "not found", false)
		return
	}
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if auth != "" {
		if _, err := nostrauth.VerifyBUD11(auth, "get", s.serverOrigin(r), rawParam, s.now()); err != nil {
			writeError(w, http.StatusUnauthorized, "unauthorized", "invalid BUD-11 get proof", false)
			return
		}
	}
	p, err := s.blobFilePath(rawParam)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "blob not found", false)
		return
	}
	if linfo, err := os.Lstat(p); err != nil || !linfo.Mode().IsRegular() {
		writeError(w, http.StatusNotFound, "not_found", "blob not found", false)
		return
	}
	f, err := os.Open(p)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "blob not found", false)
		return
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		writeError(w, http.StatusNotFound, "not_found", "blob not found", false)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", `attachment; filename="`+rawParam+`.bin"`)
	if auth != "" {
		w.Header().Set("Cache-Control", "private, no-store")
	} else {
		w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
	}
	w.Header().Set("ETag", `"`+rawParam+`"`)
	http.ServeContent(w, r, rawParam, info.ModTime(), f)
}

func (s *Server) handleBlossomList(w http.ResponseWriter, r *http.Request) {
	pubParam := strings.ToLower(strings.TrimSpace(r.PathValue("pubkey")))
	if !reHex64.MatchString(pubParam) {
		writeError(w, http.StatusBadRequest, "invalid_request", "invalid pubkey", false)
		return
	}
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if s.cfg.RequireAuthForBlossomList && auth == "" {
		writeError(w, http.StatusUnauthorized, "unauthorized", "BUD-11 list authorization required", false)
		return
	}
	if auth != "" {
		ev, err := nostrauth.VerifyBUD11(auth, "list", s.serverOrigin(r), "", s.now())
		if err != nil {
			writeError(w, http.StatusUnauthorized, "unauthorized", "invalid BUD-11 list proof", false)
			return
		}
		if ev.PubKey != pubParam {
			writeError(w, http.StatusForbidden, "forbidden", "BUD-11 list pubkey mismatch", false)
			return
		}
	}
	q := r.URL.Query()
	var sinceUnix int64
	if v := strings.TrimSpace(q.Get("since")); v != "" {
		parsed, err := strconv.ParseInt(v, 10, 64)
		if err != nil || parsed < 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid since parameter", false)
			return
		}
		sinceUnix = parsed
	}
	untilUnix := int64(1<<62 - 1)
	if v := strings.TrimSpace(q.Get("until")); v != "" {
		parsed, err := strconv.ParseInt(v, 10, 64)
		if err != nil || parsed < 0 {
			writeError(w, http.StatusBadRequest, "invalid_request", "invalid until parameter", false)
			return
		}
		untilUnix = parsed
	}
	if sinceUnix > untilUnix {
		writeError(w, http.StatusBadRequest, "invalid_request", "since must not exceed until", false)
		return
	}
	limit := 200
	if v := strings.TrimSpace(q.Get("limit")); v != "" {
		parsed, err := strconv.Atoi(v)
		if err != nil || parsed < 1 || parsed > 1000 {
			writeError(w, http.StatusBadRequest, "invalid_request", "limit must be 1..1000", false)
			return
		}
		limit = parsed
	}

	rows, err := s.store.Query(`
		SELECT b.sha256, b.size_bytes, b.mime_type, o.uploaded_unix
		FROM blossom_blob_owners o
		JOIN blossom_blobs b ON b.sha256 = o.sha256
		WHERE o.uploader_pubkey = ? AND o.uploaded_unix >= ? AND o.uploaded_unix <= ?
		ORDER BY o.uploaded_unix DESC, b.sha256 ASC
		LIMIT ?`,
		pubParam, sinceUnix, untilUnix, limit,
	)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "query blobs failed", true)
		return
	}
	defer rows.Close()

	origin := s.serverOrigin(r)
	out := make([]map[string]any, 0)
	for rows.Next() {
		var sha string
		var sizeBytes, uploadedUnix int64
		var mimeType string
		if err := rows.Scan(&sha, &sizeBytes, &mimeType, &uploadedUnix); err != nil {
			continue
		}
		out = append(out, map[string]any{
			"url":      origin + "/" + sha,
			"sha256":   sha,
			"size":     sizeBytes,
			"type":     "application/octet-stream",
			"uploaded": uploadedUnix,
		})
	}
	if err := rows.Err(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "iterate blobs failed", true)
		return
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleBlossomDelete(w http.ResponseWriter, r *http.Request) {
	shaParam := strings.ToLower(strings.TrimSpace(r.PathValue("sha256")))
	if idx := strings.IndexByte(shaParam, '.'); idx != -1 {
		shaParam = shaParam[:idx]
	}
	if !reHex64.MatchString(shaParam) {
		writeError(w, http.StatusNotFound, "not_found", "not found", false)
		return
	}
	now := s.now()
	ev, err := nostrauth.VerifyBUD11(r.Header.Get("Authorization"), "delete", s.serverOrigin(r), shaParam, now)
	if err != nil {
		writeError(w, http.StatusUnauthorized, "unauthorized", "invalid BUD-11 delete proof", false)
		return
	}
	disabled, err := s.isUserDisabled(ev.PubKey)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "check account status failed", true)
		return
	}
	if disabled {
		writeError(w, http.StatusForbidden, "forbidden", "account is disabled", false)
		return
	}
	var replayExists int
	if err := s.store.QueryRow(`SELECT 1 FROM service_auth_replays WHERE event_id = ?`, ev.ID).Scan(&replayExists); err == nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed BUD-11 delete event", false)
		return
	}
	var blobExists int
	if err := s.store.QueryRow(`SELECT 1 FROM blossom_blobs WHERE sha256 = ?`, shaParam).Scan(&blobExists); err != nil {
		writeError(w, http.StatusNotFound, "not_found", "blob not found", false)
		return
	}
	var isOwner int
	if err := s.store.QueryRow(`SELECT 1 FROM blossom_blob_owners WHERE sha256 = ? AND uploader_pubkey = ?`, shaParam, ev.PubKey).Scan(&isOwner); err != nil {
		writeError(w, http.StatusForbidden, "forbidden", "only an uploader of this blob can delete it", false)
		return
	}
	nowStr := formatSQLTime(now)
	expStr := formatSQLTime(now.Add(24 * time.Hour))
	blobPath, err := s.blobFilePath(shaParam)
	if err != nil {
		writeError(w, http.StatusNotFound, "not_found", "not found", false)
		return
	}
	s.blobMu.Lock()
	defer s.blobMu.Unlock()
	tx, err := s.store.Begin()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "tx failed", true)
		return
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`
		INSERT INTO service_auth_replays(event_id, public_key, operation, applied_at, expires_at)
		VALUES (?, ?, 'blossomDelete', ?, ?)`,
		ev.ID, ev.PubKey, nowStr, expStr,
	); err != nil {
		writeError(w, http.StatusConflict, "replay_detected", "replayed BUD-11 delete event", false)
		return
	}
	if _, err := tx.Exec(`DELETE FROM blossom_blob_owners WHERE sha256 = ? AND uploader_pubkey = ?`, shaParam, ev.PubKey); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "delete blob owner failed", true)
		return
	}
	var remainingOwners int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM blossom_blob_owners WHERE sha256 = ?`, shaParam).Scan(&remainingOwners); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "count blob owners failed", true)
		return
	}
	if remainingOwners == 0 {
		if _, err := tx.Exec(`DELETE FROM blossom_blobs WHERE sha256 = ?`, shaParam); err != nil {
			writeError(w, http.StatusInternalServerError, "internal_error", "delete blob metadata failed", true)
			return
		}
	}
	if err := tx.Commit(); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error", "commit blob delete failed", true)
		return
	}
	if remainingOwners == 0 {
		_ = os.Remove(blobPath)
	}
	w.WriteHeader(http.StatusNoContent)
}

// PruneExpired sweeps expired challenges, replay markers, idempotency entries, sessions, call rooms, and stale temp staging files.
func (s *Server) PruneExpired(now time.Time) (int64, error) {
	nowStr := formatSQLTime(now)
	var expiredActiveCalls []string
	if cRows, err := s.store.Query(`SELECT call_id FROM call_sessions WHERE expires_at <= ? AND state <> 'ended'`, nowStr); err == nil {
		for cRows.Next() {
			var cid string
			if cRows.Scan(&cid) == nil && cid != "" {
				expiredActiveCalls = append(expiredActiveCalls, cid)
			}
		}
		_ = cRows.Close()
	}
	_, _ = s.store.Exec(
		`UPDATE service_sessions SET replaced_by = NULL WHERE replaced_by IN (SELECT session_id FROM service_sessions WHERE refresh_expires_at <= ?)`,
		nowStr,
	)
	queries := []string{
		`DELETE FROM service_auth_challenges WHERE expires_at <= ?`,
		`DELETE FROM service_auth_replays WHERE expires_at <= ?`,
		`DELETE FROM call_auth_replays WHERE expires_at <= ?`,
		`DELETE FROM service_idempotency WHERE expires_at <= ?`,
		`DELETE FROM call_idempotency WHERE expires_at <= ?`,
		`DELETE FROM service_sessions WHERE refresh_expires_at <= ?`,
		`DELETE FROM service_session_families WHERE expires_at <= ?`,
		`DELETE FROM service_diagnostics WHERE expires_at <= ?`,
		`DELETE FROM service_push_subscriptions WHERE expires_at <= ?`,
		`DELETE FROM call_sessions WHERE expires_at <= ?`,
	}
	var total int64
	for _, q := range queries {
		res, err := s.store.Exec(q, nowStr)
		if err != nil {
			return total, err
		}
		if n, err := res.RowsAffected(); err == nil {
			total += n
		}
	}
	for _, cid := range expiredActiveCalls {
		s.deleteLiveKitRoom(cid)
	}
	if entries, err := os.ReadDir(s.cfg.BlobDir); err == nil {
		staleCutoff := now.Add(-15 * time.Minute)
		for _, ent := range entries {
			if strings.HasPrefix(ent.Name(), ".upload-") {
				if info, stErr := ent.Info(); stErr == nil && info.ModTime().Before(staleCutoff) {
					_ = os.Remove(filepath.Join(s.cfg.BlobDir, ent.Name()))
				}
			}
		}
	}
	return total, nil
}
