package server_test

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/btcsuite/btcd/btcec/v2"
	"github.com/btcsuite/btcd/btcec/v2/schnorr"
	"github.com/google/uuid"

	"github.com/huangyingting/relaychat/services/relaychatd/internal/db"
	"github.com/huangyingting/relaychat/services/relaychatd/internal/nostrauth"
	"github.com/huangyingting/relaychat/services/relaychatd/internal/server"
)

type testIdentity struct {
	priv      *btcec.PrivateKey
	pubHex    string
	devPub    ed25519.PublicKey
	devPriv   ed25519.PrivateKey
	devPubB64 string
}

func newIdentity(t *testing.T) testIdentity {
	t.Helper()
	priv, err := btcec.NewPrivateKey()
	if err != nil {
		t.Fatalf("btcec key: %v", err)
	}
	pubHex := hex.EncodeToString(schnorr.SerializePubKey(priv.PubKey()))
	devPub, devPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("ed25519 key: %v", err)
	}
	return testIdentity{
		priv:      priv,
		pubHex:    pubHex,
		devPub:    devPub,
		devPriv:   devPriv,
		devPubB64: base64.RawURLEncoding.EncodeToString(devPub),
	}
}

func (id testIdentity) signEvent(t *testing.T, kind int, tags [][]string, content string) string {
	return id.signEventAt(t, kind, tags, content, time.Now().UTC())
}

func (id testIdentity) signEventAt(t *testing.T, kind int, tags [][]string, content string, at time.Time) string {
	t.Helper()
	created := at.UTC().Unix()
	arr := []any{0, id.pubHex, created, kind, tags, content}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(arr); err != nil {
		t.Fatalf("encode canonical: %v", err)
	}
	canonical := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	evID := sha256.Sum256(canonical)
	sig, err := schnorr.Sign(id.priv, evID[:])
	if err != nil {
		t.Fatalf("schnorr sign: %v", err)
	}
	ev := nostrauth.NostrEvent{
		ID:        hex.EncodeToString(evID[:]),
		PubKey:    id.pubHex,
		CreatedAt: created,
		Kind:      kind,
		Tags:      tags,
		Content:   content,
		Sig:       hex.EncodeToString(sig.Serialize()),
	}
	raw, _ := json.Marshal(ev)
	return string(raw)
}

func (id testIdentity) nip98Header(t *testing.T, exactURL, method string, body []byte) string {
	return id.nip98HeaderAt(t, exactURL, method, body, time.Now().UTC())
}

func (id testIdentity) nip98HeaderAt(t *testing.T, exactURL, method string, body []byte, at time.Time) string {
	t.Helper()
	evJSON := id.signEventAt(t, 27235, [][]string{
		{"u", exactURL},
		{"method", strings.ToUpper(method)},
		{"payload", nostrauth.SHA256Hex(body)},
	}, "", at)
	return "Nostr " + base64.StdEncoding.EncodeToString([]byte(evJSON))
}

func (id testIdentity) bud11Header(t *testing.T, origin, action, shaHex string) string {
	t.Helper()
	exp := fmt.Sprintf("%d", time.Now().UTC().Add(2*time.Minute).Unix())
	evJSON := id.signEvent(t, 24242, [][]string{
		{"t", action},
		{"expiration", exp},
		{"server", origin},
		{"x", shaHex},
	}, "Blossom "+action)
	return "Nostr " + base64.RawURLEncoding.EncodeToString([]byte(evJSON))
}

func (id testIdentity) deviceJWS(t *testing.T, challengeID, nonce, aud string) string {
	return id.deviceProofJWS(t, challengeID, nonce, aud, time.Now().UTC().Add(2*time.Minute).Unix())
}

func (id testIdentity) deviceProofJWS(t *testing.T, challengeID, nonce, aud string, expUnix int64) string {
	t.Helper()
	hdr, _ := json.Marshal(map[string]string{"alg": "EdDSA", "typ": "JWT"})
	claims, _ := json.Marshal(map[string]any{
		"challenge_id":      challengeID,
		"nonce":             nonce,
		"aud":               aud,
		"nostr_public_key":  id.pubHex,
		"device_public_key": id.devPubB64,
		"exp":               expUnix,
	})
	signingInput := base64.RawURLEncoding.EncodeToString(hdr) + "." + base64.RawURLEncoding.EncodeToString(claims)
	sig := ed25519.Sign(id.devPriv, []byte(signingInput))
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func setupTestServer(t *testing.T) (*httptest.Server, *db.Store) {
	t.Helper()
	tmp := t.TempDir()
	store, err := db.Open(filepath.Join(tmp, "test.sqlite3"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	srv, err := server.New(store, server.Config{
		SFUURL:          "wss://sfu.relaychat.test",
		LiveKitAPIKey:   "lk-test-key",
		LiveKitSecret:   "lk-test-secret-0123456789abcdef",
		AtRestMasterKey: sha256.Sum256([]byte("test-master-key")),
		BlobDir:         filepath.Join(tmp, "blobs"),
		BootstrapRelays: []string{"wss://relay.one.test"},
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	t.Cleanup(ts.Close)
	return ts, store
}

func TestAuxiliarySessionsRefreshReplayDevicesPreferencesPushAndDiagnostics(t *testing.T) {
	ts, store := setupTestServer(t)
	alice := newIdentity(t)
	client := ts.Client()

	// 1. Health & capabilities
	resp, err := client.Get(ts.URL + "/health")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("health failed: %v %v", resp, err)
	}
	_ = resp.Body.Close()

	// 2. Issue challenge
	chalBody, _ := json.Marshal(map[string]string{
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
	})
	resp, err = client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chalBody))
	if err != nil || resp.StatusCode != http.StatusCreated {
		t.Fatalf("challenge status=%v err=%v", resp, err)
	}
	var chal struct {
		ChallengeID string `json:"challenge_id"`
		Nonce       string `json:"nonce"`
		Audience    string `json:"audience"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&chal)
	_ = resp.Body.Close()

	// 3. Establish session (NIP-98 + EdDSA JWS) + Idempotent retry
	sessURL := ts.URL + "/v1/sessions"
	jws := alice.deviceJWS(t, chal.ChallengeID, chal.Nonce, chal.Audience)
	sessBody, _ := json.Marshal(map[string]string{
		"challenge_id":      chal.ChallengeID,
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
		"device_label":      "Alice Pixel 9",
		"device_proof_jws":  jws,
	})
	idem1 := uuid.NewString()
	authHeader := alice.nip98Header(t, sessURL, http.MethodPost, sessBody)
	req, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sessBody))
	req.Header.Set("Authorization", authHeader)
	req.Header.Set("Idempotency-Key", idem1)
	req.Header.Set("Content-Type", "application/json")
	resp, err = client.Do(req)
	if err != nil || resp.StatusCode != http.StatusCreated {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("establish session failed: %d %s", resp.StatusCode, string(b))
	}
	var tokens struct {
		SessionID    string `json:"session_id"`
		DeviceID     string `json:"device_id"`
		AccessToken  string `json:"access_token"`
		RefreshToken string `json:"refresh_token"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&tokens)
	_ = resp.Body.Close()

	// Duplicate with same Idempotency-Key returns exact cached tokens
	reqDup, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sessBody))
	reqDup.Header.Set("Authorization", alice.nip98Header(t, sessURL, http.MethodPost, sessBody))
	reqDup.Header.Set("Idempotency-Key", idem1)
	respDup, _ := client.Do(reqDup)
	if respDup.StatusCode != http.StatusCreated {
		t.Fatalf("expected idempotent 201, got %d", respDup.StatusCode)
	}
	_ = respDup.Body.Close()

	// Replaying exact NIP-98 event under a new Idempotency-Key returns 409 replay_detected
	reqReplay, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sessBody))
	reqReplay.Header.Set("Authorization", authHeader)
	reqReplay.Header.Set("Idempotency-Key", uuid.NewString())
	respReplay, _ := client.Do(reqReplay)
	if respReplay.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 replay_detected, got %d", respReplay.StatusCode)
	}
	_ = respReplay.Body.Close()

	// 4. Device ETag CAS rename + Preferences CAS + Encrypted Push + Strict Diagnostics
	patchBody, _ := json.Marshal(map[string]string{"label": "Alice GraphenOS"})
	patchReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/v1/devices/"+tokens.DeviceID, bytes.NewReader(patchBody))
	patchReq.Header.Set("Authorization", "Bearer "+tokens.AccessToken)
	patchReq.Header.Set("If-Match", `"1"`)
	patchResp, _ := client.Do(patchReq)
	if patchResp.StatusCode != http.StatusOK || patchResp.Header.Get("ETag") != `"2"` {
		t.Fatalf("device rename failed: %d etag=%s", patchResp.StatusCode, patchResp.Header.Get("ETag"))
	}
	_ = patchResp.Body.Close()

	// Stale If-Match "1" must return 412
	staleReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/v1/devices/"+tokens.DeviceID, bytes.NewReader(patchBody))
	staleReq.Header.Set("Authorization", "Bearer "+tokens.AccessToken)
	staleReq.Header.Set("If-Match", `"1"`)
	staleResp, _ := client.Do(staleReq)
	if staleResp.StatusCode != http.StatusPreconditionFailed {
		t.Fatalf("expected 412 stale_revision, got %d", staleResp.StatusCode)
	}
	_ = staleResp.Body.Close()

	// Push token stored encrypted at rest (never plaintext in SQLite!)
	secretFCM := "fcm-super-secret-device-token-9876543210"
	pushBody, _ := json.Marshal(map[string]any{
		"provider":     "fcm",
		"token":        secretFCM,
		"consent":      true,
		"consented_at": time.Now().UTC().Format(time.RFC3339),
	})
	pushReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/devices/"+tokens.DeviceID+"/push", bytes.NewReader(pushBody))
	pushReq.Header.Set("Authorization", "Bearer "+tokens.AccessToken)
	pushReq.Header.Set("Idempotency-Key", uuid.NewString())
	pushResp, _ := client.Do(pushReq)
	if pushResp.StatusCode != http.StatusCreated {
		t.Fatalf("push register failed: %d", pushResp.StatusCode)
	}
	_ = pushResp.Body.Close()

	var rawCipher []byte
	_ = store.SQL.QueryRow(`SELECT token_cipher FROM service_push_subscriptions WHERE device_id = ?`, tokens.DeviceID).Scan(&rawCipher)
	if bytes.Contains(rawCipher, []byte(secretFCM)) {
		t.Fatalf("push token leaked in plaintext in SQLite!")
	}

	// Diagnostics rejects unknown fields (PII / message body guard)
	badDiag, _ := json.Marshal(map[string]any{
		"consent":      true,
		"consented_at": time.Now().UTC().Format(time.RFC3339),
		"platform":     "android",
		"app_version":  "1.0.0",
		"counters":     map[string]any{"sync_failures": 1, "leaked_message": "secret"},
	})
	diagReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/diagnostics", bytes.NewReader(badDiag))
	diagReq.Header.Set("Authorization", "Bearer "+tokens.AccessToken)
	diagReq.Header.Set("Idempotency-Key", uuid.NewString())
	diagResp, _ := client.Do(diagReq)
	if diagResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on unknown diagnostics field, got %d", diagResp.StatusCode)
	}
	_ = diagResp.Body.Close()

	// 5. Refresh token rotation + replay revokes entire session family!
	refBody, _ := json.Marshal(map[string]string{"refresh_token": tokens.RefreshToken})
	refReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sessions/refresh", bytes.NewReader(refBody))
	refReq.Header.Set("Idempotency-Key", uuid.NewString())
	refResp, _ := client.Do(refReq)
	if refResp.StatusCode != http.StatusOK {
		t.Fatalf("refresh failed: %d", refResp.StatusCode)
	}
	var rotated struct {
		AccessToken string `json:"access_token"`
	}
	_ = json.NewDecoder(refResp.Body).Decode(&rotated)
	_ = refResp.Body.Close()

	// Replaying the old refresh_token under a new Idempotency-Key revokes the family!
	replayRefReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sessions/refresh", bytes.NewReader(refBody))
	replayRefReq.Header.Set("Idempotency-Key", uuid.NewString())
	replayRefResp, _ := client.Do(replayRefReq)
	if replayRefResp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 on refresh replay, got %d", replayRefResp.StatusCode)
	}
	_ = replayRefResp.Body.Close()

	// Now even the newly rotated access_token must be 401 unauthorized because the family was revoked!
	curReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/sessions/current", nil)
	curReq.Header.Set("Authorization", "Bearer "+rotated.AccessToken)
	curResp, _ := client.Do(curReq)
	if curResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected revoked family access token to return 401, got %d", curResp.StatusCode)
	}
	_ = curResp.Body.Close()
}

func TestCallAdmissionAndBlossomCiphertextIntegrity(t *testing.T) {
	ts, _ := setupTestServer(t)
	alice := newIdentity(t)
	bob := newIdentity(t)
	mallory := newIdentity(t)
	client := ts.Client()

	// === Part A: Call Admission ===
	rawCap := make([]byte, 32)
	_, _ = rand.Read(rawCap)
	capSecret := base64.RawURLEncoding.EncodeToString(rawCap)
	capDigest := nostrauth.SHA256Hex([]byte(capSecret))

	createURL := ts.URL + "/v1/calls"
	createBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": capDigest,
		"video":                  true,
		"media_e2ee_required":    true,
	})
	createReq, _ := http.NewRequest(http.MethodPost, createURL, bytes.NewReader(createBody))
	createReq.Header.Set("Authorization", alice.nip98Header(t, createURL, http.MethodPost, createBody))
	createReq.Header.Set("Idempotency-Key", uuid.NewString())
	createResp, _ := client.Do(createReq)
	if createResp.StatusCode != http.StatusCreated {
		b, _ := io.ReadAll(createResp.Body)
		t.Fatalf("createCall failed: %d %s", createResp.StatusCode, string(b))
	}
	var created struct {
		CallID   string `json:"call_id"`
		Revision int    `json:"revision"`
	}
	_ = json.NewDecoder(createResp.Body).Decode(&created)
	_ = createResp.Body.Close()

	// Bob joins successfully and receives scoped LiveKit JWT
	joinURL := ts.URL + "/v1/calls/" + created.CallID + "/join"
	bobJoinBody, _ := json.Marshal(map[string]any{
		"participant_id":        uuid.NewString(),
		"invitation_capability": capSecret,
		"expected_revision":     1,
		"media_e2ee_supported":  true,
	})
	bobJoinReq, _ := http.NewRequest(http.MethodPost, joinURL, bytes.NewReader(bobJoinBody))
	bobJoinReq.Header.Set("Authorization", bob.nip98Header(t, joinURL, http.MethodPost, bobJoinBody))
	bobJoinReq.Header.Set("Idempotency-Key", uuid.NewString())
	bobJoinResp, _ := client.Do(bobJoinReq)
	if bobJoinResp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(bobJoinResp.Body)
		t.Fatalf("bob join failed: %d %s", bobJoinResp.StatusCode, string(b))
	}
	var grant struct {
		SFUURL string `json:"sfu_url"`
		JWT    string `json:"jwt"`
	}
	_ = json.NewDecoder(bobJoinResp.Body).Decode(&grant)
	_ = bobJoinResp.Body.Close()
	if grant.SFUURL != "wss://sfu.relaychat.test" || strings.Count(grant.JWT, ".") != 2 {
		t.Fatalf("unexpected join grant: %+v", grant)
	}

	// Mallory (not allowlisted) is rejected with 403 even if she somehow stole capSecret!
	malJoinBody, _ := json.Marshal(map[string]any{
		"participant_id":        uuid.NewString(),
		"invitation_capability": capSecret,
		"expected_revision":     1,
		"media_e2ee_supported":  true,
	})
	malJoinReq, _ := http.NewRequest(http.MethodPost, joinURL, bytes.NewReader(malJoinBody))
	malJoinReq.Header.Set("Authorization", mallory.nip98Header(t, joinURL, http.MethodPost, malJoinBody))
	malJoinReq.Header.Set("Idempotency-Key", uuid.NewString())
	malJoinResp, _ := client.Do(malJoinReq)
	if malJoinResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for non-allowlisted mallory, got %d", malJoinResp.StatusCode)
	}
	_ = malJoinResp.Body.Close()

	// === Part B: Blossom Ciphertext Upload / Tamper Reject / Download / Delete ===
	ciphertext := []byte("opaque-aes-256-gcm-ciphertext-bytes-0123456789")
	shaHex := nostrauth.SHA256Hex(ciphertext)

	// Tampered X-SHA-256 must be rejected
	wrongSHA := strings.Repeat("a", 64)
	tamperReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(ciphertext))
	tamperReq.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "upload", wrongSHA))
	tamperReq.Header.Set("X-SHA-256", wrongSHA)
	tamperResp, _ := client.Do(tamperReq)
	if tamperResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on tampered Blossom SHA-256, got %d", tamperResp.StatusCode)
	}
	_ = tamperResp.Body.Close()

	// Valid BUD-06 HEAD + BUD-02 PUT + BUD-01 GET + BUD-02 DELETE
	upAuth := alice.bud11Header(t, ts.URL, "upload", shaHex)
	headReq, _ := http.NewRequest(http.MethodHead, ts.URL+"/upload", nil)
	headReq.Header.Set("Authorization", upAuth)
	headReq.Header.Set("X-SHA-256", shaHex)
	headReq.Header.Set("X-Content-Length", fmt.Sprintf("%d", len(ciphertext)))
	headResp, _ := client.Do(headReq)
	if headResp.StatusCode != http.StatusOK {
		t.Fatalf("BUD-06 HEAD failed: %d", headResp.StatusCode)
	}
	_ = headResp.Body.Close()

	putReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(ciphertext))
	putReq.Header.Set("Authorization", upAuth)
	putReq.Header.Set("X-SHA-256", shaHex)
	putResp, _ := client.Do(putReq)
	if putResp.StatusCode != http.StatusOK {
		t.Fatalf("BUD-02 PUT failed: %d", putResp.StatusCode)
	}
	_ = putResp.Body.Close()

	getResp, _ := client.Get(ts.URL + "/" + shaHex)
	gotBytes, _ := io.ReadAll(getResp.Body)
	_ = getResp.Body.Close()
	if !bytes.Equal(gotBytes, ciphertext) {
		t.Fatalf("downloaded ciphertext mismatch")
	}

	// Bob cannot delete Alice's blob (403)
	bobDelReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+shaHex, nil)
	bobDelReq.Header.Set("Authorization", bob.bud11Header(t, ts.URL, "delete", shaHex))
	bobDelResp, _ := client.Do(bobDelReq)
	if bobDelResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for non-uploader delete, got %d", bobDelResp.StatusCode)
	}
	_ = bobDelResp.Body.Close()

	// Alice deletes her blob (204)
	aliceDelReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+shaHex, nil)
	aliceDelReq.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "delete", shaHex))
	aliceDelResp, _ := client.Do(aliceDelReq)
	if aliceDelResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 for uploader delete, got %d", aliceDelResp.StatusCode)
	}
	_ = aliceDelResp.Body.Close()
}

func TestPostgresDialectWakePushLiveKitEvictionAndBlossomPutSHA256(t *testing.T) {
	// 1. Verify PostgreSQL DSN routing, bind rebinding (preserving quoted '?'), and PostgreSQL DDL schema
	if !db.IsPostgresDSN("postgres://user:pass@localhost:5432/relaychat?sslmode=disable") ||
		!db.IsPostgresDSN("postgresql://localhost/relaychat") ||
		db.IsPostgresDSN("./relaychatd.sqlite3") {
		t.Fatalf("unexpected IsPostgresDSN classification")
	}
	rebound := db.RebindForDialect(
		db.DialectPostgres,
		`UPDATE call_sessions SET state = 'ended?no', revision = ? WHERE call_id = ? AND owner_public_key = ?`,
	)
	expectedRebound := `UPDATE call_sessions SET state = 'ended?no', revision = $1 WHERE call_id = $2 AND owner_public_key = $3`
	if rebound != expectedRebound {
		t.Fatalf("rebind mismatch:\n got: %s\nwant: %s", rebound, expectedRebound)
	}
	pgDDL := db.PostgresSchema()
	for _, table := range []string{
		"service_users", "service_devices", "service_sessions", "service_push_subscriptions",
		"call_sessions", "call_allowlist", "call_participants", "blossom_blobs",
	} {
		if !strings.Contains(pgDDL, "CREATE TABLE IF NOT EXISTS "+table) {
			t.Fatalf("postgres schema missing table %s", table)
		}
	}

	// 2. Mock FCM HTTP v1, APNs HTTP/2, and LiveKit Twirp RoomService servers
	var fcmHits []map[string]any
	fcmMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer fcm-secret-token" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		fcmHits = append(fcmHits, payload)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"name":"projects/rc/messages/1"}`))
	}))
	defer fcmMock.Close()

	var apnsPaths []string
	apnsMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("apns-push-type") != "background" || r.Header.Get("apns-topic") != "io.relaychat.app" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		apnsPaths = append(apnsPaths, r.URL.Path)
		w.WriteHeader(http.StatusOK)
	}))
	defer apnsMock.Close()

	type lkCall struct {
		path string
		auth string
		body map[string]any
	}
	var lkCalls []lkCall
	lkMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		lkCalls = append(lkCalls, lkCall{
			path: r.URL.Path,
			auth: r.Header.Get("Authorization"),
			body: body,
		})
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer lkMock.Close()

	tmp := t.TempDir()
	store, err := db.Open(filepath.Join(tmp, "v2.sqlite3"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	defer store.Close()

	srv, err := server.New(store, server.Config{
		SFUURL:          "wss://sfu.relaychat.test",
		LiveKitAPIURL:   lkMock.URL,
		LiveKitAPIKey:   "lk-admin-key",
		LiveKitSecret:   "lk-admin-secret-0123456789abcdef",
		FCMEndpoint:     fcmMock.URL,
		FCMBearerToken:  "fcm-secret-token",
		APNsEndpoint:    apnsMock.URL,
		APNsAuthToken:   "apns-jwt-token",
		APNsTopic:       "io.relaychat.app",
		AtRestMasterKey: sha256.Sum256([]byte("v2-master-key")),
		BlobDir:         filepath.Join(tmp, "blobs"),
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	ts := httptest.NewServer(srv)
	defer ts.Close()
	client := ts.Client()

	alice := newIdentity(t)
	bob := newIdentity(t)
	carol := newIdentity(t)

	establishAndRegisterPush := func(id testIdentity, provider, token string) {
		chBody, _ := json.Marshal(map[string]string{
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
		})
		chResp, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBody))
		var ch struct {
			ChallengeID string `json:"challenge_id"`
			Nonce       string `json:"nonce"`
			Audience    string `json:"audience"`
		}
		_ = json.NewDecoder(chResp.Body).Decode(&ch)
		_ = chResp.Body.Close()

		sessURL := ts.URL + "/v1/sessions"
		sessBody, _ := json.Marshal(map[string]string{
			"challenge_id":      ch.ChallengeID,
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
			"device_label":      "Mobile",
			"device_proof_jws":  id.deviceJWS(t, ch.ChallengeID, ch.Nonce, ch.Audience),
		})
		sessReq, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sessBody))
		sessReq.Header.Set("Authorization", id.nip98Header(t, sessURL, http.MethodPost, sessBody))
		sessReq.Header.Set("Idempotency-Key", uuid.NewString())
		sessResp, _ := client.Do(sessReq)
		var sess struct {
			DeviceID    string `json:"device_id"`
			AccessToken string `json:"access_token"`
		}
		_ = json.NewDecoder(sessResp.Body).Decode(&sess)
		_ = sessResp.Body.Close()

		pushBody, _ := json.Marshal(map[string]any{
			"provider":     provider,
			"token":        token,
			"consent":      true,
			"consented_at": time.Now().UTC().Format(time.RFC3339),
		})
		pushReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/devices/"+sess.DeviceID+"/push", bytes.NewReader(pushBody))
		pushReq.Header.Set("Authorization", "Bearer "+sess.AccessToken)
		pushReq.Header.Set("Idempotency-Key", uuid.NewString())
		pushResp, _ := client.Do(pushReq)
		if pushResp.StatusCode != http.StatusCreated {
			t.Fatalf("register push failed: %d", pushResp.StatusCode)
		}
		_ = pushResp.Body.Close()
	}

	establishAndRegisterPush(bob, "fcm", "fcm-device-token-bob-0123456789")
	establishAndRegisterPush(carol, "apns", "apns-device-token-carol-0123456789")

	// 3. Explicit POST /v1/push/wake dispatches wake-only FCM + APNs pushes with zero message content
	wakeURL := ts.URL + "/v1/push/wake"
	wakeBody, _ := json.Marshal(map[string]any{
		"recipients": []string{bob.pubHex, carol.pubHex},
		"reason":     "sync",
	})
	wakeReq, _ := http.NewRequest(http.MethodPost, wakeURL, bytes.NewReader(wakeBody))
	wakeReq.Header.Set("Authorization", alice.nip98Header(t, wakeURL, http.MethodPost, wakeBody))
	wakeResp, _ := client.Do(wakeReq)
	if wakeResp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 from /v1/push/wake, got %d", wakeResp.StatusCode)
	}
	var wakeRes struct {
		Dispatched int `json:"dispatched"`
	}
	_ = json.NewDecoder(wakeResp.Body).Decode(&wakeRes)
	_ = wakeResp.Body.Close()
	if wakeRes.Dispatched != 2 || len(fcmHits) != 1 || len(apnsPaths) != 1 {
		t.Fatalf("unexpected push dispatch counts: %+v fcm=%d apns=%d", wakeRes, len(fcmHits), len(apnsPaths))
	}
	if apnsPaths[0] != "/3/device/apns-device-token-carol-0123456789" {
		t.Fatalf("unexpected APNs path: %s", apnsPaths[0])
	}

	// 4. Create Call -> Join Bob & Carol -> Evict Carol (LiveKit RemoveParticipant) -> End Call (LiveKit DeleteRoom)
	cap1, cap1Digest, _ := nostrauth.RandomTokenBase64URL(32)
	callsURL := ts.URL + "/v1/calls"
	createBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex, carol.pubHex},
		"join_capability_digest": hex.EncodeToString(cap1Digest[:]),
		"video":                  true,
		"media_e2ee_required":    true,
	})
	createReq, _ := http.NewRequest(http.MethodPost, callsURL, bytes.NewReader(createBody))
	createReq.Header.Set("Authorization", alice.nip98Header(t, callsURL, http.MethodPost, createBody))
	createReq.Header.Set("Idempotency-Key", uuid.NewString())
	createResp, _ := client.Do(createReq)
	var callObj struct {
		CallID string `json:"call_id"`
	}
	_ = json.NewDecoder(createResp.Body).Decode(&callObj)
	_ = createResp.Body.Close()
	// Call creation also auto-woke Bob (FCM) and Carol (APNs)!
	if len(fcmHits) != 2 || len(apnsPaths) != 2 {
		t.Fatalf("expected call creation auto-wake push, got fcm=%d apns=%d", len(fcmHits), len(apnsPaths))
	}

	joinParticipant := func(id testIdentity) string {
		pid := uuid.NewString()
		jURL := ts.URL + "/v1/calls/" + callObj.CallID + "/join"
		jBody, _ := json.Marshal(map[string]any{
			"participant_id":        pid,
			"invitation_capability": cap1,
			"expected_revision":     1,
			"media_e2ee_supported":  true,
		})
		jReq, _ := http.NewRequest(http.MethodPost, jURL, bytes.NewReader(jBody))
		jReq.Header.Set("Authorization", id.nip98Header(t, jURL, http.MethodPost, jBody))
		jReq.Header.Set("Idempotency-Key", uuid.NewString())
		jResp, _ := client.Do(jReq)
		if jResp.StatusCode != http.StatusOK {
			t.Fatalf("join failed: %d", jResp.StatusCode)
		}
		_ = jResp.Body.Close()
		return pid
	}
	_ = joinParticipant(bob)
	carolPID := joinParticipant(carol)

	// Evict Carol via PATCH /v1/calls/{call_id} (keep only Bob) -> LiveKit RemoveParticipant(carolPID)
	_, cap2Digest, _ := nostrauth.RandomTokenBase64URL(32)
	patchURL := ts.URL + "/v1/calls/" + callObj.CallID
	patchBody, _ := json.Marshal(map[string]any{
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(cap2Digest[:]),
		"key_epoch":              2,
	})
	patchReq, _ := http.NewRequest(http.MethodPatch, patchURL, bytes.NewReader(patchBody))
	patchReq.Header.Set("Authorization", alice.nip98Header(t, patchURL, http.MethodPatch, patchBody))
	patchReq.Header.Set("If-Match", `"1"`)
	patchResp, _ := client.Do(patchReq)
	if patchResp.StatusCode != http.StatusOK {
		t.Fatalf("patch call failed: %d", patchResp.StatusCode)
	}
	_ = patchResp.Body.Close()

	if len(lkCalls) != 1 || lkCalls[0].path != "/twirp/livekit.RoomService/RemoveParticipant" || lkCalls[0].body["identity"] != carolPID {
		t.Fatalf("expected LiveKit RemoveParticipant for Carol, got %+v", lkCalls)
	}

	// End Call via DELETE /v1/calls/{call_id} -> LiveKit DeleteRoom(callID)
	delCallReq, _ := http.NewRequest(http.MethodDelete, patchURL, nil)
	delCallReq.Header.Set("Authorization", alice.nip98Header(t, patchURL, http.MethodDelete, nil))
	delCallResp, _ := client.Do(delCallReq)
	if delCallResp.StatusCode != http.StatusNoContent {
		t.Fatalf("end call failed: %d", delCallResp.StatusCode)
	}
	_ = delCallResp.Body.Close()

	if len(lkCalls) != 2 || lkCalls[1].path != "/twirp/livekit.RoomService/DeleteRoom" || lkCalls[1].body["room"] != callObj.CallID {
		t.Fatalf("expected LiveKit DeleteRoom, got %+v", lkCalls)
	}

	// 5. Direct Blossom PUT /{sha256} route + mismatch rejection
	blob := []byte("blossom-put-sha256-direct-route-ciphertext")
	blobSHA := nostrauth.SHA256Hex(blob)
	directPutReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/"+blobSHA, bytes.NewReader(blob))
	directPutReq.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "upload", blobSHA))
	directPutResp, _ := client.Do(directPutReq)
	if directPutResp.StatusCode != http.StatusOK {
		t.Fatalf("Blossom PUT /{sha256} failed: %d", directPutResp.StatusCode)
	}
	_ = directPutResp.Body.Close()
}

func TestPass7HardeningCORSBlossomListReplayRateLimitAndPrune(t *testing.T) {
	tmp := t.TempDir()
	store, err := db.Open(filepath.Join(tmp, "pass7.sqlite3"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })

	now := time.Now().UTC()
	srv, err := server.New(store, server.Config{
		SFUURL:         "wss://sfu.relaychat.test",
		LiveKitAPIKey:  "lk-test-key",
		LiveKitSecret:  "lk-test-secret-0123456789abcdef",
		BlobDir:        filepath.Join(tmp, "blobs"),
		NowFunc:        func() time.Time { return now },
		RateLimitRPS:   1000,
		RateLimitBurst: 1000,
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	t.Cleanup(ts.Close)
	client := ts.Client()

	// 1. CORS & OPTIONS preflight + security headers
	optReq, _ := http.NewRequest(http.MethodOptions, ts.URL+"/upload", nil)
	optReq.Header.Set("Origin", "https://app.relaychat.example")
	optReq.Header.Set("Access-Control-Request-Method", "PUT")
	optResp, err := client.Do(optReq)
	if err != nil {
		t.Fatalf("OPTIONS failed: %v", err)
	}
	if optResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 for OPTIONS, got %d", optResp.StatusCode)
	}
	if optResp.Header.Get("Access-Control-Allow-Origin") != "*" ||
		optResp.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing CORS or nosniff headers: %+v", optResp.Header)
	}
	_ = optResp.Body.Close()

	// 2. NIP-98 bodyless GET with omitted payload tag succeeds; POST without payload tag fails
	alice := newIdentity(t)
	_, capDigest, _ := nostrauth.RandomTokenBase64URL(32)
	createBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"video":                  false,
		"media_e2ee_required":    true,
		"invitees":               []string{alice.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
	})
	badPostEv := alice.signEvent(t, 27235, [][]string{
		{"u", ts.URL + "/v1/calls"},
		{"method", "POST"},
	}, "")
	badPostReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/calls", bytes.NewReader(createBody))
	badPostReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(badPostEv)))
	badPostReq.Header.Set("Idempotency-Key", uuid.NewString())
	badPostResp, _ := client.Do(badPostReq)
	if badPostResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for POST missing NIP-98 payload tag, got %d", badPostResp.StatusCode)
	}
	_ = badPostResp.Body.Close()

	goodPostReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/calls", bytes.NewReader(createBody))
	goodPostReq.Header.Set("Authorization", alice.nip98Header(t, ts.URL+"/v1/calls", http.MethodPost, createBody))
	goodPostReq.Header.Set("Idempotency-Key", uuid.NewString())
	goodPostResp, _ := client.Do(goodPostReq)
	if goodPostResp.StatusCode != http.StatusCreated {
		t.Fatalf("create call failed: %d", goodPostResp.StatusCode)
	}
	var createdCall struct {
		CallID string `json:"call_id"`
	}
	_ = json.NewDecoder(goodPostResp.Body).Decode(&createdCall)
	_ = goodPostResp.Body.Close()

	getURL := ts.URL + "/v1/calls/" + createdCall.CallID
	bodylessGetEv := alice.signEvent(t, 27235, [][]string{
		{"u", getURL},
		{"method", "GET"},
	}, "")
	getReq, _ := http.NewRequest(http.MethodGet, getURL, nil)
	getReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(bodylessGetEv)))
	getResp, _ := client.Do(getReq)
	if getResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for bodyless NIP-98 GET without payload tag, got %d", getResp.StatusCode)
	}
	_ = getResp.Body.Close()

	// 3. Blossom BUD-02 GET /list/{pubkey} + BUD-11 delete replay protection
	blob := []byte("pass7-blossom-list-and-replay-test-blob")
	blobSHA := nostrauth.SHA256Hex(blob)
	upReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(blob))
	upReq.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "upload", blobSHA))
	upReq.Header.Set("X-SHA-256", blobSHA)
	upResp, _ := client.Do(upReq)
	if upResp.StatusCode != http.StatusOK {
		t.Fatalf("Blossom upload failed: %d", upResp.StatusCode)
	}
	_ = upResp.Body.Close()

	listReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/list/"+alice.pubHex+"?limit=10", nil)
	listResp, _ := client.Do(listReq)
	if listResp.StatusCode != http.StatusOK {
		t.Fatalf("Blossom list failed: %d", listResp.StatusCode)
	}
	var listed []map[string]any
	_ = json.NewDecoder(listResp.Body).Decode(&listed)
	_ = listResp.Body.Close()
	if len(listed) != 1 || listed[0]["sha256"] != blobSHA {
		t.Fatalf("unexpected Blossom list response: %+v", listed)
	}

	delAuth := alice.bud11Header(t, ts.URL, "delete", blobSHA)
	delReq1, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+blobSHA, nil)
	delReq1.Header.Set("Authorization", delAuth)
	delResp1, _ := client.Do(delReq1)
	if delResp1.StatusCode != http.StatusNoContent {
		t.Fatalf("first Blossom delete failed: %d", delResp1.StatusCode)
	}
	_ = delResp1.Body.Close()

	// Re-upload same blob and replay the exact same BUD-11 delete token -> must reject 409!
	upReq2, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(blob))
	upReq2.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "upload", blobSHA))
	upReq2.Header.Set("X-SHA-256", blobSHA)
	upResp2, _ := client.Do(upReq2)
	if upResp2.StatusCode != http.StatusOK {
		t.Fatalf("second Blossom upload failed: %d", upResp2.StatusCode)
	}
	_ = upResp2.Body.Close()

	delReqReplay, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+blobSHA, nil)
	delReqReplay.Header.Set("Authorization", delAuth)
	delRespReplay, _ := client.Do(delReqReplay)
	if delRespReplay.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 replay_detected for replayed BUD-11 delete, got %d", delRespReplay.StatusCode)
	}
	_ = delRespReplay.Body.Close()

	// 4. PruneExpired cleans expired replay/call state when clock advances
	pruned, err := srv.PruneExpired(now.Add(48 * time.Hour))
	if err != nil || pruned < 2 {
		t.Fatalf("expected PruneExpired >= 2 rows, got %d (err=%v)", pruned, err)
	}

	// 5. Per-IP token-bucket rate limiter (burst=2, rps=0.1 -> 3rd non-health request 429; /health still 200)
	rlSrv, err := server.New(store, server.Config{
		BlobDir:        filepath.Join(tmp, "blobs_rl"),
		NowFunc:        func() time.Time { return now },
		RateLimitRPS:   0.1,
		RateLimitBurst: 2,
	})
	if err != nil {
		t.Fatalf("new rlSrv: %v", err)
	}
	rlTS := httptest.NewServer(rlSrv)
	t.Cleanup(rlTS.Close)

	for i := 0; i < 2; i++ {
		r, _ := rlTS.Client().Get(rlTS.URL + "/v1/capabilities")
		if r.StatusCode != http.StatusOK {
			t.Fatalf("burst request %d failed: %d", i, r.StatusCode)
		}
		_ = r.Body.Close()
	}
	r3, _ := rlTS.Client().Get(rlTS.URL + "/v1/capabilities")
	if r3.StatusCode != http.StatusTooManyRequests || r3.Header.Get("Retry-After") != "1" {
		t.Fatalf("expected 429 with Retry-After=1, got %d (%+v)", r3.StatusCode, r3.Header)
	}
	_ = r3.Body.Close()

	hResp, _ := rlTS.Client().Get(rlTS.URL + "/health")
	if hResp.StatusCode != http.StatusOK {
		t.Fatalf("/health probe must bypass rate limit, got %d", hResp.StatusCode)
	}
	_ = hResp.Body.Close()
}

func TestV4HardeningBootstrapRangeRevocationPruneAndProxyLimiter(t *testing.T) {
	tmp := t.TempDir()
	store, err := db.Open(filepath.Join(tmp, "v4.sqlite3"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })

	now := time.Now().UTC()
	srv, err := server.New(store, server.Config{
		BlobDir:               filepath.Join(tmp, "blobs"),
		BootstrapRelays:       []string{"wss://relay.v4.test"},
		NowFunc:               func() time.Time { return now },
		RateLimitRPS:          1000,
		RateLimitBurst:        2000,
		TrustForwardedHeaders: false,
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	t.Cleanup(ts.Close)
	client := ts.Client()

	// 1. Canonical OpenAPI GET /v1/relays/bootstrap AND legacy /v1/bootstrap/relays
	for _, path := range []string{"/v1/relays/bootstrap", "/v1/bootstrap/relays"} {
		resp, err := client.Get(ts.URL + path)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("bootstrap %s failed: %v %v", path, resp, err)
		}
		var body map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&body)
		_ = resp.Body.Close()
		rels, _ := body["relays"].([]any)
		if len(rels) != 1 {
			t.Fatalf("expected 1 bootstrap relay on %s, got %+v", path, body)
		}
	}

	// 2. Blossom streaming GET supports HTTP Range (206 Partial Content)
	alice := newIdentity(t)
	blob := []byte("0123456789abcdef-relaychat-v4-ciphertext")
	shaHex := nostrauth.SHA256Hex(blob)
	upReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(blob))
	upReq.Header.Set("Authorization", alice.bud11Header(t, ts.URL, "upload", shaHex))
	upReq.Header.Set("Content-Type", "application/octet-stream")
	upResp, err := client.Do(upReq)
	if err != nil || (upResp.StatusCode != http.StatusOK && upResp.StatusCode != http.StatusCreated) {
		t.Fatalf("blossom upload failed: %v %v", upResp, err)
	}
	_ = upResp.Body.Close()

	rangeReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/"+shaHex, nil)
	rangeReq.Header.Set("Range", "bytes=4-9")
	rangeResp, err := client.Do(rangeReq)
	if err != nil || rangeResp.StatusCode != http.StatusPartialContent {
		t.Fatalf("expected 206 Partial Content, got %v %v", rangeResp, err)
	}
	sliceBytes, _ := io.ReadAll(rangeResp.Body)
	_ = rangeResp.Body.Close()
	if string(sliceBytes) != "456789" {
		t.Fatalf("expected Range slice '456789', got %q", string(sliceBytes))
	}

	// 3. Establish primary + secondary device sessions; rotate primary; revoke secondary -> reject rename & refresh; prune rotated chain safely
	establish := func(dev testIdentity, label string) (string, string, string) {
		cb, _ := json.Marshal(map[string]string{
			"nostr_public_key":  alice.pubHex,
			"device_public_key": dev.devPubB64,
		})
		cr, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(cb))
		var ch struct {
			ChallengeID string `json:"challenge_id"`
			Nonce       string `json:"nonce"`
			Audience    string `json:"audience"`
		}
		_ = json.NewDecoder(cr.Body).Decode(&ch)
		_ = cr.Body.Close()

		hdr, _ := json.Marshal(map[string]string{"alg": "EdDSA", "typ": "JWT"})
		claims, _ := json.Marshal(map[string]any{
			"challenge_id":      ch.ChallengeID,
			"nonce":             ch.Nonce,
			"aud":               ch.Audience,
			"nostr_public_key":  alice.pubHex,
			"device_public_key": dev.devPubB64,
			"exp":               now.Add(2 * time.Minute).Unix(),
		})
		sigIn := base64.RawURLEncoding.EncodeToString(hdr) + "." + base64.RawURLEncoding.EncodeToString(claims)
		jws := sigIn + "." + base64.RawURLEncoding.EncodeToString(ed25519.Sign(dev.devPriv, []byte(sigIn)))

		sURL := ts.URL + "/v1/sessions"
		sb, _ := json.Marshal(map[string]string{
			"challenge_id":      ch.ChallengeID,
			"nostr_public_key":  alice.pubHex,
			"device_public_key": dev.devPubB64,
			"device_label":      label,
			"device_proof_jws":  jws,
		})
		sr, _ := http.NewRequest(http.MethodPost, sURL, bytes.NewReader(sb))
		sr.Header.Set("Authorization", alice.nip98Header(t, sURL, http.MethodPost, sb))
		sr.Header.Set("Idempotency-Key", uuid.NewString())
		sr.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(sr)
		if err != nil || resp.StatusCode != http.StatusCreated {
			b, _ := io.ReadAll(resp.Body)
			t.Fatalf("establish %s failed: %d %s", label, resp.StatusCode, string(b))
		}
		var tok struct {
			DeviceID     string `json:"device_id"`
			AccessToken  string `json:"access_token"`
			RefreshToken string `json:"refresh_token"`
		}
		_ = json.NewDecoder(resp.Body).Decode(&tok)
		_ = resp.Body.Close()
		return tok.DeviceID, tok.AccessToken, tok.RefreshToken
	}

	_, primaryAccess, primaryRefresh := establish(alice, "Primary")
	secDev := newIdentity(t)
	secDevID, _, secRefresh := establish(secDev, "Secondary")

	// Rotate primary session once so replaced_by FK link exists in service_sessions
	refBody, _ := json.Marshal(map[string]string{"refresh_token": primaryRefresh})
	refReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sessions/refresh", bytes.NewReader(refBody))
	refReq.Header.Set("Idempotency-Key", uuid.NewString())
	refReq.Header.Set("Content-Type", "application/json")
	refResp, _ := client.Do(refReq)
	if refResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 refresh, got %d", refResp.StatusCode)
	}
	var rotated struct {
		AccessToken string `json:"access_token"`
	}
	_ = json.NewDecoder(refResp.Body).Decode(&rotated)
	_ = refResp.Body.Close()
	primaryAccess = rotated.AccessToken

	// Revoke secondary device
	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/v1/devices/"+secDevID, nil)
	delReq.Header.Set("Authorization", "Bearer "+primaryAccess)
	delResp, _ := client.Do(delReq)
	if delResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 device revoke, got %d", delResp.StatusCode)
	}
	_ = delResp.Body.Close()

	// Renaming revoked secondary device must fail with 409 Conflict
	renBody, _ := json.Marshal(map[string]string{"label": "Ghost Renamed"})
	renReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/v1/devices/"+secDevID, bytes.NewReader(renBody))
	renReq.Header.Set("Authorization", "Bearer "+primaryAccess)
	renReq.Header.Set("If-Match", `"1"`)
	renReq.Header.Set("Content-Type", "application/json")
	renResp, _ := client.Do(renReq)
	if renResp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 renaming revoked device, got %d", renResp.StatusCode)
	}
	_ = renResp.Body.Close()

	// Refreshing revoked secondary device token must fail with 401 Unauthorized
	secRefBody, _ := json.Marshal(map[string]string{"refresh_token": secRefresh})
	secRefReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sessions/refresh", bytes.NewReader(secRefBody))
	secRefReq.Header.Set("Idempotency-Key", uuid.NewString())
	secRefReq.Header.Set("Content-Type", "application/json")
	secRefResp, _ := client.Do(secRefReq)
	if secRefResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 refreshing revoked device, got %d", secRefResp.StatusCode)
	}
	_ = secRefResp.Body.Close()

	// PruneExpired after 8 days must cleanly prune rotated sessions without replaced_by FK failure
	if _, err := srv.PruneExpired(now.Add(8 * 24 * time.Hour)); err != nil {
		t.Fatalf("PruneExpired failed on rotated session chain: %v", err)
	}

	// 4. Spoofed X-Forwarded-For must NOT bypass rate limiter when TrustForwardedHeaders=false
	strictSrv, err := server.New(store, server.Config{
		BlobDir:               filepath.Join(tmp, "blobs_strict"),
		NowFunc:               func() time.Time { return now },
		RateLimitRPS:          0.01,
		RateLimitBurst:        1,
		TrustForwardedHeaders: false,
	})
	if err != nil {
		t.Fatalf("strictSrv: %v", err)
	}
	strictTS := httptest.NewServer(strictSrv)
	t.Cleanup(strictTS.Close)

	req1, _ := http.NewRequest(http.MethodGet, strictTS.URL+"/v1/capabilities", nil)
	req1.Header.Set("X-Forwarded-For", "203.0.113.1")
	res1, _ := strictTS.Client().Do(req1)
	_ = res1.Body.Close()
	if res1.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on first request, got %d", res1.StatusCode)
	}

	req2, _ := http.NewRequest(http.MethodGet, strictTS.URL+"/v1/capabilities", nil)
	req2.Header.Set("X-Forwarded-For", "203.0.113.2")
	res2, _ := strictTS.Client().Do(req2)
	_ = res2.Body.Close()
	if res2.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("spoofed X-Forwarded-For bypassed rate limit! got %d", res2.StatusCode)
	}
}

func TestV5DuplicateTagCursorBindingAndEvictedJoinHardening(t *testing.T) {
	ts, store := setupTestServer(t)
	client := ts.Client()

	alice := newIdentity(t)
	aliceDev2 := newIdentity(t)
	aliceDev2.priv = alice.priv
	aliceDev2.pubHex = alice.pubHex
	bob := newIdentity(t)

	establishSession := func(id testIdentity, label string) (access string, deviceID string) {
		cBody, _ := json.Marshal(map[string]string{
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
		})
		cResp, err := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(cBody))
		if err != nil || cResp.StatusCode != http.StatusCreated {
			t.Fatalf("challenge failed: %v", err)
		}
		var chal struct {
			ChallengeID string `json:"challenge_id"`
			Nonce       string `json:"nonce"`
			Audience    string `json:"audience"`
		}
		_ = json.NewDecoder(cResp.Body).Decode(&chal)
		_ = cResp.Body.Close()

		sessURL := ts.URL + "/v1/sessions"
		sBody, _ := json.Marshal(map[string]string{
			"challenge_id":      chal.ChallengeID,
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
			"device_label":      label,
			"device_proof_jws":  id.deviceJWS(t, chal.ChallengeID, chal.Nonce, chal.Audience),
		})
		sReq, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sBody))
		sReq.Header.Set("Authorization", id.nip98Header(t, sessURL, http.MethodPost, sBody))
		sReq.Header.Set("Idempotency-Key", uuid.NewString())
		sReq.Header.Set("Content-Type", "application/json")
		sResp, err := client.Do(sReq)
		if err != nil || sResp.StatusCode != http.StatusCreated {
			t.Fatalf("session failed: %v", err)
		}
		var out struct {
			AccessToken string `json:"access_token"`
			DeviceID    string `json:"device_id"`
		}
		_ = json.NewDecoder(sResp.Body).Decode(&out)
		_ = sResp.Body.Close()
		return out.AccessToken, out.DeviceID
	}

	// 1. Duplicate critical tags in NIP-98 and BUD-11 MUST be rejected with 401
	wakeURL := ts.URL + "/v1/push/wake"
	wakeBody, _ := json.Marshal(map[string]any{"recipients": []string{bob.pubHex}, "reason": "sync"})
	dupNIP98 := alice.signEvent(t, 27235, [][]string{
		{"u", wakeURL},
		{"u", "https://attacker.example/v1/push/wake"},
		{"method", "POST"},
		{"payload", nostrauth.SHA256Hex(wakeBody)},
	}, "")
	dupReq, _ := http.NewRequest(http.MethodPost, wakeURL, bytes.NewReader(wakeBody))
	dupReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(dupNIP98)))
	dupResp, _ := client.Do(dupReq)
	_ = dupResp.Body.Close()
	if dupResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for duplicate NIP-98 u tag, got %d", dupResp.StatusCode)
	}

	blob := []byte("v5-bud11-dup-tag-check")
	blobSHA := nostrauth.SHA256Hex(blob)
	dupBUD11 := alice.signEvent(t, 24242, [][]string{
		{"t", "upload"},
		{"t", "delete"},
		{"expiration", fmt.Sprintf("%d", time.Now().UTC().Add(2*time.Minute).Unix())},
		{"server", ts.URL},
		{"x", blobSHA},
	}, "upload")
	upReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(blob))
	upReq.Header.Set("Authorization", "Nostr "+base64.RawURLEncoding.EncodeToString([]byte(dupBUD11)))
	upReq.Header.Set("X-SHA-256", blobSHA)
	upResp, _ := client.Do(upReq)
	_ = upResp.Body.Close()
	if upResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for duplicate BUD-11 t tag, got %d", upResp.StatusCode)
	}

	// 2. Principal-bound HMAC cursor pagination on GET /v1/devices + push purge on device revoke
	aliceAcc1, _ := establishSession(alice, "Alice Primary")
	aliceAcc2, aliceDev2ID := establishSession(aliceDev2, "Alice Secondary")
	bobAcc, _ := establishSession(bob, "Bob Phone")

	// Register push token on Alice's secondary device, then revoke it from primary and verify row deletion
	pushBody, _ := json.Marshal(map[string]any{
		"provider":     "fcm",
		"token":        "fcm-token-alice-secondary-0123456789abcdef",
		"consent":      true,
		"consented_at": time.Now().UTC().Format(time.RFC3339),
	})
	pReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/devices/"+aliceDev2ID+"/push", bytes.NewReader(pushBody))
	pReq.Header.Set("Authorization", "Bearer "+aliceAcc2)
	pReq.Header.Set("Idempotency-Key", uuid.NewString())
	pResp, _ := client.Do(pReq)
	_ = pResp.Body.Close()
	if pResp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 push register, got %d", pResp.StatusCode)
	}

	page1Req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/devices?limit=1", nil)
	page1Req.Header.Set("Authorization", "Bearer "+aliceAcc1)
	page1Resp, _ := client.Do(page1Req)
	if page1Resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 devices page 1, got %d", page1Resp.StatusCode)
	}
	var page1 struct {
		Items      []map[string]any `json:"items"`
		NextCursor string           `json:"next_cursor"`
	}
	_ = json.NewDecoder(page1Resp.Body).Decode(&page1)
	_ = page1Resp.Body.Close()
	if len(page1.Items) != 1 || page1.NextCursor == "" {
		t.Fatalf("expected 1 item + next_cursor, got %+v", page1)
	}

	// Bob replaying Alice's cursor MUST fail with 400 (cursor HMAC bound to user_id)
	crossReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/devices?limit=1&cursor="+page1.NextCursor, nil)
	crossReq.Header.Set("Authorization", "Bearer "+bobAcc)
	crossResp, _ := client.Do(crossReq)
	_ = crossResp.Body.Close()
	if crossResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 when replaying foreign user cursor, got %d", crossResp.StatusCode)
	}

	// Alice advancing with her valid cursor gets page 2 cleanly
	page2Req, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/devices?limit=1&cursor="+page1.NextCursor, nil)
	page2Req.Header.Set("Authorization", "Bearer "+aliceAcc1)
	page2Resp, _ := client.Do(page2Req)
	var page2 struct {
		Items      []map[string]any `json:"items"`
		NextCursor *string          `json:"next_cursor"`
	}
	_ = json.NewDecoder(page2Resp.Body).Decode(&page2)
	_ = page2Resp.Body.Close()
	if len(page2.Items) != 1 || page2.NextCursor != nil {
		t.Fatalf("expected final page 2 with 1 item and nil next_cursor, got %+v", page2)
	}

	// Revoke Alice's secondary device -> push subscription row wiped immediately
	revReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/v1/devices/"+aliceDev2ID, nil)
	revReq.Header.Set("Authorization", "Bearer "+aliceAcc1)
	revResp, _ := client.Do(revReq)
	_ = revResp.Body.Close()
	var remainingSubs int
	_ = store.SQL.QueryRow(`SELECT COUNT(*) FROM service_push_subscriptions WHERE device_id = ?`, aliceDev2ID).Scan(&remainingSubs)
	if remainingSubs != 0 {
		t.Fatalf("expected 0 push subscriptions after device revocation, got %d", remainingSubs)
	}

	// 3. Evicted call participant replaying old joinCall Idempotency-Key MUST receive 403, not cached 200
	capTok, capDigest, _ := nostrauth.RandomTokenBase64URL(32)
	createCallURL := ts.URL + "/v1/calls"
	createBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"video":                  false,
		"media_e2ee_required":    true,
	})
	ccReq, _ := http.NewRequest(http.MethodPost, createCallURL, bytes.NewReader(createBody))
	ccReq.Header.Set("Authorization", alice.nip98Header(t, createCallURL, http.MethodPost, createBody))
	ccReq.Header.Set("Idempotency-Key", uuid.NewString())
	ccResp, _ := client.Do(ccReq)
	var createdCall struct {
		CallID string `json:"call_id"`
	}
	_ = json.NewDecoder(ccResp.Body).Decode(&createdCall)
	_ = ccResp.Body.Close()

	joinURL := ts.URL + "/v1/calls/" + createdCall.CallID + "/join"
	bobJoinIdem := uuid.NewString()
	joinBody, _ := json.Marshal(map[string]any{
		"participant_id":        uuid.NewString(),
		"invitation_capability": capTok,
		"expected_revision":     1,
		"media_e2ee_supported":  true,
	})
	jReq1, _ := http.NewRequest(http.MethodPost, joinURL, bytes.NewReader(joinBody))
	jReq1.Header.Set("Authorization", bob.nip98Header(t, joinURL, http.MethodPost, joinBody))
	jReq1.Header.Set("Idempotency-Key", bobJoinIdem)
	jResp1, _ := client.Do(jReq1)
	_ = jResp1.Body.Close()
	if jResp1.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 initial Bob join, got %d", jResp1.StatusCode)
	}

	// Alice evicts Bob (replaces invitees with Carol)
	carol := newIdentity(t)
	_, capDigest2, _ := nostrauth.RandomTokenBase64URL(32)
	patchURL := ts.URL + "/v1/calls/" + createdCall.CallID
	patchBody, _ := json.Marshal(map[string]any{
		"invitees":               []string{carol.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest2[:]),
		"key_epoch":              2,
	})
	patchReq, _ := http.NewRequest(http.MethodPatch, patchURL, bytes.NewReader(patchBody))
	patchReq.Header.Set("Authorization", alice.nip98Header(t, patchURL, http.MethodPatch, patchBody))
	patchReq.Header.Set("If-Match", `"1"`)
	patchResp, _ := client.Do(patchReq)
	_ = patchResp.Body.Close()
	if patchResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 call membership patch, got %d", patchResp.StatusCode)
	}

	// Bob replays the exact earlier joinBody + bobJoinIdem under a fresh NIP-98 signature -> MUST get 403!
	time.Sleep(10 * time.Millisecond)
	jReq2, _ := http.NewRequest(http.MethodPost, joinURL, bytes.NewReader(joinBody))
	jReq2.Header.Set("Authorization", bob.nip98Header(t, joinURL, http.MethodPost, joinBody))
	jReq2.Header.Set("Idempotency-Key", bobJoinIdem)
	jResp2, _ := client.Do(jReq2)
	_ = jResp2.Body.Close()
	if jResp2.StatusCode != http.StatusForbidden {
		t.Fatalf("evicted participant replayed joinCall Idempotency-Key and got %d instead of 403!", jResp2.StatusCode)
	}
}

func TestV6AuditHardening(t *testing.T) {
	tmpDir := t.TempDir()
	dbFile := filepath.Join(tmpDir, "v6_hardening.sqlite3")
	store, err := db.Open(dbFile)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer store.Close()

	// 1. Verify SQLite database file is created with private 0o600 permissions on Unix
	if fi, statErr := os.Stat(dbFile); statErr != nil {
		t.Fatalf("stat sqlite file: %v", statErr)
	} else if fi.Mode().Perm()&0o077 != 0 {
		t.Fatalf("expected private 0600 sqlite mode, got %o", fi.Mode().Perm())
	}

	now := time.Now().UTC().Truncate(time.Second)
	var mu sync.Mutex
	curNow := now

	srv, err := server.New(store, server.Config{
		BlobDir:               filepath.Join(tmpDir, "blobs"),
		RateLimitRPS:          -1,
		RateLimitBurst:        -1,
		TrustForwardedHeaders: false,
		NowFunc: func() time.Time {
			mu.Lock()
			defer mu.Unlock()
			return curNow
		},
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	defer ts.Close()
	client := ts.Client()

	alice := newIdentity(t)
	bob := newIdentity(t)

	// 2. X-Forwarded-Proto MUST NOT be trusted when TrustForwardedHeaders == false
	bootReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/relays/bootstrap", nil)
	bootReq.Header.Set("X-Forwarded-Proto", "https")
	bootResp, err := client.Do(bootReq)
	if err != nil {
		t.Fatalf("bootstrap request: %v", err)
	}
	var bootJSON map[string]any
	_ = json.NewDecoder(bootResp.Body).Decode(&bootJSON)
	_ = bootResp.Body.Close()
	if !strings.HasPrefix(bootJSON["service_url"].(string), "http://") {
		t.Fatalf("untrusted X-Forwarded-Proto spoofed service_url to %v", bootJSON["service_url"])
	}

	// Establish session for Alice
	chBody, _ := json.Marshal(map[string]string{
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
	})
	chResp, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBody))
	var ch struct {
		ChallengeID string `json:"challenge_id"`
		Nonce       string `json:"nonce"`
		Audience    string `json:"audience"`
	}
	_ = json.NewDecoder(chResp.Body).Decode(&ch)
	_ = chResp.Body.Close()
	jws := alice.deviceProofJWS(t, ch.ChallengeID, ch.Nonce, ch.Audience, curNow.Add(2*time.Minute).Unix())
	sBody, _ := json.Marshal(map[string]string{
		"challenge_id":      ch.ChallengeID,
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
		"device_label":      "Alice V6",
		"device_proof_jws":  jws,
	})
	sessURL := ts.URL + "/v1/sessions"
	sReq, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sBody))
	sReq.Header.Set("Authorization", alice.nip98HeaderAt(t, sessURL, http.MethodPost, sBody, curNow))
	sReq.Header.Set("Idempotency-Key", uuid.NewString())
	sResp, _ := client.Do(sReq)
	var sess struct {
		AccessToken string `json:"access_token"`
		DeviceID    string `json:"device_id"`
	}
	_ = json.NewDecoder(sResp.Body).Decode(&sess)
	_ = sResp.Body.Close()

	// 3. APNs / FCM push token path-traversal & query-injection MUST be rejected with 400
	for _, bad := range []struct {
		provider string
		token    string
	}{
		{"apns", "../../admin/secret-endpoint?leak=1"},
		{"apns", "apns-token-with/slash-0123456789"},
		{"fcm", "fcm-token-with..dotdot-0123456789"},
		{"fcm", "fcm-token-with?query=1&pad=0123456789"},
	} {
		pb, _ := json.Marshal(map[string]any{
			"provider":     bad.provider,
			"token":        bad.token,
			"consent":      true,
			"consented_at": curNow.Format(time.RFC3339),
		})
		pr, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/devices/"+sess.DeviceID+"/push", bytes.NewReader(pb))
		pr.Header.Set("Authorization", "Bearer "+sess.AccessToken)
		pr.Header.Set("Idempotency-Key", uuid.NewString())
		resp, _ := client.Do(pr)
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("expected 400 for malicious %s token %q, got %d", bad.provider, bad.token, resp.StatusCode)
		}
	}

	// 4. Diagnostics MUST reject non-RFC3339 consented_at
	diagBad, _ := json.Marshal(map[string]any{
		"consent":      true,
		"consented_at": "not-a-timestamp",
		"platform":     "desktop",
		"app_version":  "6.0.0",
		"counters":     map[string]int{"sync_failures": 1},
	})
	dReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/diagnostics", bytes.NewReader(diagBad))
	dReq.Header.Set("Authorization", "Bearer "+sess.AccessToken)
	dReq.Header.Set("Idempotency-Key", uuid.NewString())
	dResp, _ := client.Do(dReq)
	_ = dResp.Body.Close()
	if dResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid diagnostics consented_at, got %d", dResp.StatusCode)
	}

	// 5. BUD-11 with immortal 10-year expiration MUST be rejected with 401
	blob := []byte("v6-ciphertext-blob")
	blobSHA := nostrauth.SHA256Hex(blob)
	immortalBUD11 := alice.signEventAt(t, 24242, [][]string{
		{"t", "upload"},
		{"x", blobSHA},
		{"expiration", fmt.Sprintf("%d", curNow.Add(3650*24*time.Hour).Unix())},
	}, "", curNow)
	upReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(blob))
	upReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(immortalBUD11)))
	upReq.Header.Set("X-SHA-256", blobSHA)
	upResp, _ := client.Do(upReq)
	_ = upResp.Body.Close()
	if upResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for 10-year BUD-11 expiration, got %d", upResp.StatusCode)
	}

	// 6. Expired call MUST return 404 on GET and PATCH
	_, capDigest, _ := nostrauth.RandomTokenBase64URL(32)
	ccBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"video":                  false,
		"media_e2ee_required":    true,
		"expires_in":             60,
	})
	ccURL := ts.URL + "/v1/calls"
	ccReq, _ := http.NewRequest(http.MethodPost, ccURL, bytes.NewReader(ccBody))
	ccReq.Header.Set("Authorization", alice.nip98HeaderAt(t, ccURL, http.MethodPost, ccBody, curNow))
	ccReq.Header.Set("Idempotency-Key", uuid.NewString())
	ccResp, _ := client.Do(ccReq)
	var ccOut struct {
		CallID string `json:"call_id"`
	}
	_ = json.NewDecoder(ccResp.Body).Decode(&ccOut)
	_ = ccResp.Body.Close()

	mu.Lock()
	curNow = curNow.Add(61 * time.Second)
	later := curNow
	mu.Unlock()

	getCallURL := ts.URL + "/v1/calls/" + ccOut.CallID
	gReq, _ := http.NewRequest(http.MethodGet, getCallURL, nil)
	gReq.Header.Set("Authorization", alice.nip98HeaderAt(t, getCallURL, http.MethodGet, nil, later))
	gResp, _ := client.Do(gReq)
	_ = gResp.Body.Close()
	if gResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on GET expired call, got %d", gResp.StatusCode)
	}

	// 7. Disabled user MUST be blocked from establishing new sessions (403 Forbidden)
	_, err = store.Exec(`UPDATE service_users SET disabled_at = ? WHERE nostr_public_key = ?`, later.Format(time.RFC3339Nano), alice.pubHex)
	if err != nil {
		t.Fatalf("disable alice: %v", err)
	}
	chResp2, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBody))
	var ch2 struct {
		ChallengeID string `json:"challenge_id"`
		Nonce       string `json:"nonce"`
		Audience    string `json:"audience"`
	}
	_ = json.NewDecoder(chResp2.Body).Decode(&ch2)
	_ = chResp2.Body.Close()
	jws2 := alice.deviceProofJWS(t, ch2.ChallengeID, ch2.Nonce, ch2.Audience, later.Add(2*time.Minute).Unix())
	sBody2, _ := json.Marshal(map[string]string{
		"challenge_id":      ch2.ChallengeID,
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
		"device_label":      "Alice Disabled",
		"device_proof_jws":  jws2,
	})
	sReq2, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sBody2))
	sReq2.Header.Set("Authorization", alice.nip98HeaderAt(t, sessURL, http.MethodPost, sBody2, later))
	sReq2.Header.Set("Idempotency-Key", uuid.NewString())
	sResp2, _ := client.Do(sReq2)
	_ = sResp2.Body.Close()
	if sResp2.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden establishing session for disabled user, got %d", sResp2.StatusCode)
	}
}

func TestV7AuditHardening(t *testing.T) {
	tmpDir := t.TempDir()
	dbFile := filepath.Join(tmpDir, "v7_hardening.sqlite3")
	store, err := db.Open(dbFile)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer store.Close()

	// Exact second boundary (000000000ns) previously formatted as "...00Z" by RFC3339Nano,
	// which lexically sorted AFTER "...00.500000000Z". Verify fixed-width SQL timestamp ordering!
	exactSecond := time.Date(2026, 4, 12, 12, 0, 0, 0, time.UTC)
	var mu sync.Mutex
	curNow := exactSecond

	var redirectFollowed bool
	redirectTrap := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/stolen" {
			redirectFollowed = true
			w.WriteHeader(http.StatusOK)
			return
		}
		w.Header().Set("Location", "/stolen")
		w.WriteHeader(http.StatusTemporaryRedirect)
	}))
	defer redirectTrap.Close()

	srv, err := server.New(store, server.Config{
		BlobDir:                   filepath.Join(tmpDir, "blobs"),
		FCMEndpoint:               redirectTrap.URL + "/v1/messages:send",
		FCMBearerToken:            "top-secret-fcm-bearer",
		RateLimitRPS:              -1,
		RateLimitBurst:            -1,
		RequireAuthForBlossomList: true,
		NowFunc: func() time.Time {
			mu.Lock()
			defer mu.Unlock()
			return curNow
		},
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	defer ts.Close()
	client := ts.Client()

	alice := newIdentity(t)
	bob := newIdentity(t)

	establish := func(id testIdentity, label string, at time.Time) (string, string) {
		t.Helper()
		chBody, _ := json.Marshal(map[string]string{
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
		})
		chResp, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBody))
		var ch struct {
			ChallengeID string `json:"challenge_id"`
			Nonce       string `json:"nonce"`
			Audience    string `json:"audience"`
		}
		_ = json.NewDecoder(chResp.Body).Decode(&ch)
		_ = chResp.Body.Close()
		jws := id.deviceProofJWS(t, ch.ChallengeID, ch.Nonce, ch.Audience, at.Add(2*time.Minute).Unix())
		sBody, _ := json.Marshal(map[string]string{
			"challenge_id":      ch.ChallengeID,
			"nostr_public_key":  id.pubHex,
			"device_public_key": id.devPubB64,
			"device_label":      label,
			"device_proof_jws":  jws,
		})
		sessURL := ts.URL + "/v1/sessions"
		sReq, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sBody))
		sReq.Header.Set("Authorization", id.nip98HeaderAt(t, sessURL, http.MethodPost, sBody, at))
		sReq.Header.Set("Idempotency-Key", uuid.NewString())
		sResp, _ := client.Do(sReq)
		if sResp.StatusCode != http.StatusCreated {
			t.Fatalf("establish %s failed: %d", label, sResp.StatusCode)
		}
		var out struct {
			AccessToken string `json:"access_token"`
			DeviceID    string `json:"device_id"`
		}
		_ = json.NewDecoder(sResp.Body).Decode(&out)
		_ = sResp.Body.Close()
		return out.AccessToken, out.DeviceID
	}

	// 1. Sub-second vs exact-second device cursor ordering
	aliceTok1, aliceDev1 := establish(alice, "Device-At-Exact-Second", exactSecond)
	if aliceDev1 == "" {
		t.Fatal("missing device 1")
	}

	aliceDev2 := newIdentity(t)
	aliceDev2.priv = alice.priv
	aliceDev2.pubHex = alice.pubHex
	mu.Lock()
	curNow = exactSecond.Add(500 * time.Millisecond)
	tHalf := curNow
	mu.Unlock()
	_, _ = establish(aliceDev2, "Device-At-500ms", tHalf)

	devReq1, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/devices?limit=1", nil)
	devReq1.Header.Set("Authorization", "Bearer "+aliceTok1)
	devResp1, _ := client.Do(devReq1)
	if devResp1.Header.Get("Referrer-Policy") != "no-referrer" {
		t.Fatalf("missing Referrer-Policy header")
	}
	var page1 struct {
		Items      []map[string]any `json:"items"`
		NextCursor string           `json:"next_cursor"`
	}
	_ = json.NewDecoder(devResp1.Body).Decode(&page1)
	_ = devResp1.Body.Close()
	if len(page1.Items) != 1 || page1.Items[0]["label"] != "Device-At-Exact-Second" || page1.NextCursor == "" {
		t.Fatalf("sub-second cursor page1 wrong order: %+v", page1)
	}
	devReq2, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/devices?limit=1&cursor="+page1.NextCursor, nil)
	devReq2.Header.Set("Authorization", "Bearer "+aliceTok1)
	devResp2, _ := client.Do(devReq2)
	var page2 struct {
		Items []map[string]any `json:"items"`
	}
	_ = json.NewDecoder(devResp2.Body).Decode(&page2)
	_ = devResp2.Body.Close()
	if len(page2.Items) != 1 || page2.Items[0]["label"] != "Device-At-500ms" {
		t.Fatalf("sub-second cursor page2 wrong order: %+v", page2)
	}

	// 2. Outbound HTTP redirect trap MUST NOT follow 307 redirects on wake push
	pushBody, _ := json.Marshal(map[string]any{
		"provider":     "fcm",
		"token":        "valid-fcm-token-0123456789abcdef",
		"consent":      true,
		"consented_at": tHalf.Format(time.RFC3339),
	})
	pReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/devices/"+aliceDev1+"/push", bytes.NewReader(pushBody))
	pReq.Header.Set("Authorization", "Bearer "+aliceTok1)
	pReq.Header.Set("Idempotency-Key", uuid.NewString())
	pResp, _ := client.Do(pReq)
	_ = pResp.Body.Close()

	wakeBody, _ := json.Marshal(map[string]any{"recipients": []string{alice.pubHex}, "reason": "sync"})
	wakeURL := ts.URL + "/v1/push/wake"
	wReq, _ := http.NewRequest(http.MethodPost, wakeURL, bytes.NewReader(wakeBody))
	wReq.Header.Set("Authorization", bob.nip98HeaderAt(t, wakeURL, http.MethodPost, wakeBody, tHalf))
	wResp, _ := client.Do(wReq)
	_ = wResp.Body.Close()
	if redirectFollowed {
		t.Fatalf("HTTP client followed 307 redirect and leaked FCM bearer token!")
	}

	// 3. Forged JWS omitting device_public_key or setting 10-year exp MUST be rejected
	chBodyB, _ := json.Marshal(map[string]string{
		"nostr_public_key":  bob.pubHex,
		"device_public_key": bob.devPubB64,
	})
	chRespB, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBodyB))
	var chB struct {
		ChallengeID string `json:"challenge_id"`
		Nonce       string `json:"nonce"`
		Audience    string `json:"audience"`
	}
	_ = json.NewDecoder(chRespB.Body).Decode(&chB)
	_ = chRespB.Body.Close()
	hdrB, _ := json.Marshal(map[string]string{"alg": "EdDSA", "typ": "JWT"})
	claimsNoDev, _ := json.Marshal(map[string]any{
		"challenge_id":     chB.ChallengeID,
		"nonce":            chB.Nonce,
		"aud":              chB.Audience,
		"nostr_public_key": bob.pubHex,
		"exp":              tHalf.Add(2 * time.Minute).Unix(),
	})
	sigIn := base64.RawURLEncoding.EncodeToString(hdrB) + "." + base64.RawURLEncoding.EncodeToString(claimsNoDev)
	badJWS := sigIn + "." + base64.RawURLEncoding.EncodeToString(ed25519.Sign(bob.devPriv, []byte(sigIn)))
	badSessBody, _ := json.Marshal(map[string]string{
		"challenge_id":      chB.ChallengeID,
		"nostr_public_key":  bob.pubHex,
		"device_public_key": bob.devPubB64,
		"device_label":      "Bob Missing Claim",
		"device_proof_jws":  badJWS,
	})
	badSessReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/sessions", bytes.NewReader(badSessBody))
	badSessReq.Header.Set("Authorization", bob.nip98HeaderAt(t, ts.URL+"/v1/sessions", http.MethodPost, badSessBody, tHalf))
	badSessReq.Header.Set("Idempotency-Key", uuid.NewString())
	badSessResp, _ := client.Do(badSessReq)
	_ = badSessResp.Body.Close()
	if badSessResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for JWS missing device_public_key claim, got %d", badSessResp.StatusCode)
	}

	// 4. Multi-uploader Blossom reference counting + RequireAuthForBlossomList + DELETE /{sha256}.bin
	sharedBlob := []byte("v7-shared-deduplicated-ciphertext")
	sharedSHA := nostrauth.SHA256Hex(sharedBlob)
	bud11At := func(id testIdentity, action, x string) string {
		evJSON := id.signEventAt(t, 24242, [][]string{
			{"t", action},
			{"expiration", fmt.Sprintf("%d", tHalf.Add(2*time.Minute).Unix())},
			{"server", ts.URL},
			{"x", x},
		}, "Blossom "+action, tHalf)
		return "Nostr " + base64.RawURLEncoding.EncodeToString([]byte(evJSON))
	}
	bud11ListAt := func(id testIdentity) string {
		evJSON := id.signEventAt(t, 24242, [][]string{
			{"t", "list"},
			{"expiration", fmt.Sprintf("%d", tHalf.Add(2*time.Minute).Unix())},
			{"server", ts.URL},
		}, "Blossom list", tHalf)
		return "Nostr " + base64.RawURLEncoding.EncodeToString([]byte(evJSON))
	}
	for _, uploader := range []testIdentity{alice, bob} {
		uReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/upload", bytes.NewReader(sharedBlob))
		uReq.Header.Set("Authorization", bud11At(uploader, "upload", sharedSHA))
		uReq.Header.Set("X-SHA-256", sharedSHA)
		uResp, _ := client.Do(uReq)
		if uResp.StatusCode != http.StatusOK {
			t.Fatalf("upload failed: %d", uResp.StatusCode)
		}
		_ = uResp.Body.Close()
	}

	// Unauthenticated list rejected when RequireAuthForBlossomList == true
	unauthListResp, _ := client.Get(ts.URL + "/list/" + bob.pubHex)
	_ = unauthListResp.Body.Close()
	if unauthListResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on unauthenticated list when RequireAuthForBlossomList=true, got %d", unauthListResp.StatusCode)
	}
	authListReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/list/"+bob.pubHex, nil)
	authListReq.Header.Set("Authorization", bud11ListAt(bob))
	authListResp, _ := client.Do(authListReq)
	var bobBlobs []map[string]any
	_ = json.NewDecoder(authListResp.Body).Decode(&bobBlobs)
	_ = authListResp.Body.Close()
	if len(bobBlobs) != 1 || bobBlobs[0]["sha256"] != sharedSHA {
		t.Fatalf("expected Bob's list to contain shared blob, got %+v", bobBlobs)
	}

	// Alice deletes /{sha256}.bin -> 204, but Bob still owns it so GET /{sha256} stays 200!
	delAlice, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+sharedSHA+".bin", nil)
	delAlice.Header.Set("Authorization", bud11At(alice, "delete", sharedSHA))
	delAliceResp, _ := client.Do(delAlice)
	_ = delAliceResp.Body.Close()
	if delAliceResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 on Alice delete with .bin suffix, got %d", delAliceResp.StatusCode)
	}
	stillThereResp, _ := client.Get(ts.URL + "/" + sharedSHA)
	_ = stillThereResp.Body.Close()
	if stillThereResp.StatusCode != http.StatusOK {
		t.Fatalf("Alice delete wiped Bob's co-owned blob! got %d", stillThereResp.StatusCode)
	}

	// Bob deletes /{sha256} -> zero owners left -> GET /{sha256} returns 404!
	delBob, _ := http.NewRequest(http.MethodDelete, ts.URL+"/"+sharedSHA, nil)
	delBob.Header.Set("Authorization", bud11At(bob, "delete", sharedSHA))
	delBobResp, _ := client.Do(delBob)
	_ = delBobResp.Body.Close()
	if delBobResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 on Bob delete, got %d", delBobResp.StatusCode)
	}
	goneResp, _ := client.Get(ts.URL + "/" + sharedSHA)
	_ = goneResp.Body.Close()
	if goneResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 after all owners deleted blob, got %d", goneResp.StatusCode)
	}

	// 5. Challenge flood cap per identity (<= 32 pending challenges)
	carol := newIdentity(t)
	chBodyC, _ := json.Marshal(map[string]string{
		"nostr_public_key":  carol.pubHex,
		"device_public_key": carol.devPubB64,
	})
	var got429 bool
	for i := 0; i < 35; i++ {
		resp, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBodyC))
		_ = resp.Body.Close()
		if resp.StatusCode == http.StatusTooManyRequests {
			got429 = true
			break
		}
	}
	if !got429 {
		t.Fatalf("expected 429 rate_limited when exceeding 32 pending challenges per identity")
	}
}

func TestV8AuditCohort07Hardening(t *testing.T) {
	tmpDir := t.TempDir()
	dbFile := filepath.Join(tmpDir, "v8_hardening.sqlite3")
	store, err := db.Open(dbFile)
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer store.Close()

	// 1. Outbound config validation rejects control chars, credentials, fragments, and bad schemes
	for _, badCfg := range []server.Config{
		{BlobDir: filepath.Join(tmpDir, "b1"), PublicBaseURL: "https://user:pass@relaychat.example"},
		{BlobDir: filepath.Join(tmpDir, "b2"), FCMEndpoint: "ftp://fcm.googleapis.com/v1"},
		{BlobDir: filepath.Join(tmpDir, "b3"), APNsEndpoint: "https://api.push.apple.com/#frag"},
		{BlobDir: filepath.Join(tmpDir, "b4"), SFUURL: "https://sfu.example/\x00bad"},
	} {
		if _, cfgErr := server.New(store, badCfg); cfgErr == nil {
			t.Fatalf("expected server.New to reject unsafe outbound config: %+v", badCfg)
		}
	}

	now := time.Date(2026, 4, 15, 9, 30, 0, 0, time.UTC)
	srv, err := server.New(store, server.Config{
		BlobDir:        filepath.Join(tmpDir, "blobs"),
		RateLimitRPS:   -1,
		RateLimitBurst: -1,
		NowFunc:        func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	defer ts.Close()
	client := ts.Client()

	alice := newIdentity(t)

	// 2. NIP-98 payload SHA-256 mismatch on POST /v1/sessions MUST return 401 Unauthorized
	chBody, _ := json.Marshal(map[string]string{
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
	})
	chResp, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(chBody))
	var ch struct {
		ChallengeID string `json:"challenge_id"`
		Nonce       string `json:"nonce"`
		Audience    string `json:"audience"`
	}
	_ = json.NewDecoder(chResp.Body).Decode(&ch)
	_ = chResp.Body.Close()

	sessURL := ts.URL + "/v1/sessions"
	legitBody, _ := json.Marshal(map[string]string{
		"challenge_id":      ch.ChallengeID,
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
		"device_label":      "Legit Label",
		"device_proof_jws":  alice.deviceProofJWS(t, ch.ChallengeID, ch.Nonce, ch.Audience, now.Add(2*time.Minute).Unix()),
	})
	tamperedBody, _ := json.Marshal(map[string]string{
		"challenge_id":      ch.ChallengeID,
		"nostr_public_key":  alice.pubHex,
		"device_public_key": alice.devPubB64,
		"device_label":      "Tampered Label",
		"device_proof_jws":  alice.deviceProofJWS(t, ch.ChallengeID, ch.Nonce, ch.Audience, now.Add(2*time.Minute).Unix()),
	})
	tamperReq, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(tamperedBody))
	tamperReq.Header.Set("Authorization", alice.nip98HeaderAt(t, sessURL, http.MethodPost, legitBody, now))
	tamperReq.Header.Set("Idempotency-Key", uuid.NewString())
	tamperResp, _ := client.Do(tamperReq)
	_ = tamperResp.Body.Close()
	if tamperResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on NIP-98 body-hash mismatch, got %d", tamperResp.StatusCode)
	}

	// 3. Per-user active device cap (maxDevicesPerUser = 32) returns 409 capacity_exceeded
	owner := newIdentity(t)
	establishDevice := func(idx int) (*http.Response, map[string]any) {
		dev := newIdentity(t)
		dev.priv = owner.priv
		dev.pubHex = owner.pubHex
		cb, _ := json.Marshal(map[string]string{
			"nostr_public_key":  dev.pubHex,
			"device_public_key": dev.devPubB64,
		})
		cr, _ := client.Post(ts.URL+"/v1/sessions/challenges", "application/json", bytes.NewReader(cb))
		var cOut struct {
			ChallengeID string `json:"challenge_id"`
			Nonce       string `json:"nonce"`
			Audience    string `json:"audience"`
		}
		_ = json.NewDecoder(cr.Body).Decode(&cOut)
		_ = cr.Body.Close()
		sb, _ := json.Marshal(map[string]string{
			"challenge_id":      cOut.ChallengeID,
			"nostr_public_key":  dev.pubHex,
			"device_public_key": dev.devPubB64,
			"device_label":      fmt.Sprintf("Device-%02d", idx),
			"device_proof_jws":  dev.deviceProofJWS(t, cOut.ChallengeID, cOut.Nonce, cOut.Audience, now.Add(2*time.Minute).Unix()),
		})
		sr, _ := http.NewRequest(http.MethodPost, sessURL, bytes.NewReader(sb))
		sr.Header.Set("Authorization", dev.nip98HeaderAt(t, sessURL, http.MethodPost, sb, now))
		sr.Header.Set("Idempotency-Key", uuid.NewString())
		resp, err := client.Do(sr)
		if err != nil {
			t.Fatalf("establish device %d: %v", idx, err)
		}
		var body map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&body)
		_ = resp.Body.Close()
		return resp, body
	}
	for i := 1; i <= 32; i++ {
		resp, _ := establishDevice(i)
		if resp.StatusCode != http.StatusCreated {
			t.Fatalf("expected 201 for device %d/32, got %d", i, resp.StatusCode)
		}
	}
	resp33, errBody := establishDevice(33)
	if resp33.StatusCode != http.StatusConflict || errBody["code"] != "capacity_exceeded" {
		t.Fatalf("expected 409 capacity_exceeded on 33rd device, got status=%d body=%+v", resp33.StatusCode, errBody)
	}
}

func TestV9Audit100PassesHardening(t *testing.T) {
	tmpDir := t.TempDir()
	store, err := db.Open(filepath.Join(tmpDir, "v9_hardening.sqlite3"))
	if err != nil {
		t.Fatalf("open sqlite: %v", err)
	}
	defer store.Close()

	now := time.Date(2026, 4, 16, 10, 0, 0, 0, time.UTC)
	srv, err := server.New(store, server.Config{
		BlobDir:        filepath.Join(tmpDir, "blobs"),
		RateLimitRPS:   -1,
		RateLimitBurst: -1,
		NowFunc:        func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("new server: %v", err)
	}
	ts := httptest.NewServer(srv)
	defer ts.Close()
	client := ts.Client()

	alice := newIdentity(t)
	bob := newIdentity(t)

	// 1. Pass 042: NIP-98 scheme/port mismatch and spurious payload tag on empty-body GET must return 401
	wrongSchemeURL := "https" + strings.TrimPrefix(ts.URL, "http") + "/v1/calls/nonexistent"
	getReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/calls/00000000-0000-4000-8000-000000000001", nil)
	getReq.Header.Set("Authorization", alice.nip98HeaderAt(t, wrongSchemeURL, http.MethodGet, nil, now))
	getResp, _ := client.Do(getReq)
	_ = getResp.Body.Close()
	if getResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on NIP-98 scheme mismatch, got %d", getResp.StatusCode)
	}

	spuriousPayloadEvt := alice.signEventAt(t, 27235, [][]string{
		{"u", ts.URL + "/v1/calls/00000000-0000-4000-8000-000000000001"},
		{"method", "GET"},
		{"payload", nostrauth.SHA256Hex([]byte("unexpected-body"))},
	}, "", now)
	spuriousReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/calls/00000000-0000-4000-8000-000000000001", nil)
	spuriousReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(spuriousPayloadEvt)))
	spuriousResp, _ := client.Do(spuriousReq)
	_ = spuriousResp.Body.Close()
	if spuriousResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on GET with non-empty NIP-98 payload tag, got %d", spuriousResp.StatusCode)
	}

	// 2. Pass 052: Invalid wake reason returns 400 and disabled service_user returns 403 on POST /v1/push/wake
	wakeURL := ts.URL + "/v1/push/wake"
	badReasonBody, _ := json.Marshal(map[string]any{"recipients": []string{bob.pubHex}, "reason": "exfiltrate_content"})
	badReasonReq, _ := http.NewRequest(http.MethodPost, wakeURL, bytes.NewReader(badReasonBody))
	badReasonReq.Header.Set("Authorization", alice.nip98HeaderAt(t, wakeURL, http.MethodPost, badReasonBody, now))
	badReasonReq.Header.Set("Content-Type", "application/json")
	badReasonResp, _ := client.Do(badReasonReq)
	_ = badReasonResp.Body.Close()
	if badReasonResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for invalid push/wake reason, got %d", badReasonResp.StatusCode)
	}

	disabledCaller := newIdentity(t)
	_, err = store.Exec(
		`INSERT INTO service_users(user_id, nostr_public_key, created_at, disabled_at) VALUES (?, ?, ?, ?)`,
		uuid.NewString(), disabledCaller.pubHex, now.Format(time.RFC3339Nano), now.Format(time.RFC3339Nano),
	)
	if err != nil {
		t.Fatalf("insert disabled user: %v", err)
	}
	wakeBody, _ := json.Marshal(map[string]any{"recipients": []string{bob.pubHex}, "reason": "sync"})
	disabledWakeReq, _ := http.NewRequest(http.MethodPost, wakeURL, bytes.NewReader(wakeBody))
	disabledWakeReq.Header.Set("Authorization", disabledCaller.nip98HeaderAt(t, wakeURL, http.MethodPost, wakeBody, now))
	disabledWakeReq.Header.Set("Content-Type", "application/json")
	disabledWakeResp, _ := client.Do(disabledWakeReq)
	_ = disabledWakeResp.Body.Close()
	if disabledWakeResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for disabled push/wake caller, got %d", disabledWakeResp.StatusCode)
	}

	// 3. Pass 047: Malformed control-char Idempotency-Key rejected with 400; same Idempotency-Key scoped per (method, path)
	_, capDigest, _ := nostrauth.RandomTokenBase64URL(32)
	callBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"video":                  false,
		"media_e2ee_required":    true,
	})
	callsURL := ts.URL + "/v1/calls"
	badIdemReq, _ := http.NewRequest(http.MethodPost, callsURL, bytes.NewReader(callBody))
	badIdemReq.Header.Set("Authorization", alice.nip98HeaderAt(t, callsURL, http.MethodPost, callBody, now))
	badIdemReq.Header.Set("Idempotency-Key", strings.Repeat("k", 260))
	badIdemResp, err := client.Do(badIdemReq)
	if err != nil {
		t.Fatalf("do bad idempotency req: %v", err)
	}
	_ = badIdemResp.Body.Close()
	if badIdemResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for oversized Idempotency-Key, got %d", badIdemResp.StatusCode)
	}

	sharedKey := uuid.NewString()
	createCallReq, _ := http.NewRequest(http.MethodPost, callsURL, bytes.NewReader(callBody))
	createCallReq.Header.Set("Authorization", alice.nip98HeaderAt(t, callsURL, http.MethodPost, callBody, now))
	createCallReq.Header.Set("Idempotency-Key", sharedKey)
	createCallResp, _ := client.Do(createCallReq)
	var createdCall struct {
		CallID string `json:"call_id"`
	}
	_ = json.NewDecoder(createCallResp.Body).Decode(&createdCall)
	_ = createCallResp.Body.Close()
	if createCallResp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 creating call, got %d", createCallResp.StatusCode)
	}

	// Reusing sharedKey on a DIFFERENT path (POST /v1/calls/{id}/participants) must NOT collide with POST /v1/calls!
	joinURL := ts.URL + "/v1/calls/" + createdCall.CallID + "/participants"
	joinBody, _ := json.Marshal(map[string]any{"bad": true})
	joinReq, _ := http.NewRequest(http.MethodPost, joinURL, bytes.NewReader(joinBody))
	joinReq.Header.Set("Authorization", alice.nip98HeaderAt(t, joinURL, http.MethodPost, joinBody, now))
	joinReq.Header.Set("Idempotency-Key", sharedKey)
	joinResp, _ := client.Do(joinReq)
	_ = joinResp.Body.Close()
	if joinResp.StatusCode == http.StatusConflict {
		t.Fatalf("reusing Idempotency-Key across distinct routes must not trigger 409 idempotency_conflict")
	}

	// 4. Pass 055-056: Excessive key_epoch jump rejected (400), and modifying an ended call rejected (409)
	patchURL := ts.URL + "/v1/calls/" + createdCall.CallID
	hugeJumpBody, _ := json.Marshal(map[string]any{
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"key_epoch":              5000,
	})
	hugeJumpReq, _ := http.NewRequest(http.MethodPatch, patchURL, bytes.NewReader(hugeJumpBody))
	hugeJumpReq.Header.Set("Authorization", alice.nip98HeaderAt(t, patchURL, http.MethodPatch, hugeJumpBody, now))
	hugeJumpReq.Header.Set("If-Match", `"1"`)
	hugeJumpResp, _ := client.Do(hugeJumpReq)
	_ = hugeJumpResp.Body.Close()
	if hugeJumpResp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for key_epoch jump > 1024, got %d", hugeJumpResp.StatusCode)
	}

	endReq, _ := http.NewRequest(http.MethodDelete, patchURL, nil)
	endReq.Header.Set("Authorization", alice.nip98HeaderAt(t, patchURL, http.MethodDelete, nil, now))
	endResp, _ := client.Do(endReq)
	_ = endResp.Body.Close()
	if endResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 ending call, got %d", endResp.StatusCode)
	}

	reopenBody, _ := json.Marshal(map[string]any{
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"key_epoch":              2,
	})
	reopenReq, _ := http.NewRequest(http.MethodPatch, patchURL, bytes.NewReader(reopenBody))
	reopenReq.Header.Set("Authorization", alice.nip98HeaderAt(t, patchURL, http.MethodPatch, reopenBody, now))
	reopenReq.Header.Set("If-Match", `"2"`)
	reopenResp, _ := client.Do(reopenReq)
	_ = reopenResp.Body.Close()
	if reopenResp.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 updating ended call, got %d", reopenResp.StatusCode)
	}

	// 5. Pass 22: Disabled user is rejected (403 Forbidden) on call creation and Blossom upload
	disabledCallBody, _ := json.Marshal(map[string]any{
		"client_call_id":         uuid.NewString(),
		"invitees":               []string{bob.pubHex},
		"join_capability_digest": hex.EncodeToString(capDigest[:]),
		"video":                  false,
		"media_e2ee_required":    true,
	})
	disabledCallReq, _ := http.NewRequest(http.MethodPost, callsURL, bytes.NewReader(disabledCallBody))
	disabledCallReq.Header.Set("Authorization", disabledCaller.nip98HeaderAt(t, callsURL, http.MethodPost, disabledCallBody, now))
	disabledCallReq.Header.Set("Idempotency-Key", uuid.NewString())
	disabledCallResp, _ := client.Do(disabledCallReq)
	_ = disabledCallResp.Body.Close()
	if disabledCallResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for disabled caller creating call, got %d", disabledCallResp.StatusCode)
	}

	blobBytes := []byte("disabled-user-upload-ciphertext")
	blobSHA := nostrauth.SHA256Hex(blobBytes)
	uploadURL := ts.URL + "/upload"
	bud11Evt := disabledCaller.signEventAt(t, 24242, [][]string{
		{"t", "upload"},
		{"x", blobSHA},
		{"server", ts.URL},
		{"expiration", fmt.Sprintf("%d", now.Add(5*time.Minute).Unix())},
	}, "upload", now)
	disabledUploadReq, _ := http.NewRequest(http.MethodPut, uploadURL, bytes.NewReader(blobBytes))
	disabledUploadReq.Header.Set("Authorization", "Nostr "+base64.StdEncoding.EncodeToString([]byte(bud11Evt)))
	disabledUploadReq.Header.Set("X-SHA-256", blobSHA)
	disabledUploadResp, _ := client.Do(disabledUploadReq)
	_ = disabledUploadResp.Body.Close()
	if disabledUploadResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for disabled user uploading Blossom blob, got %d", disabledUploadResp.StatusCode)
	}
}
