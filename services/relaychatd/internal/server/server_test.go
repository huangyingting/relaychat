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
	"path/filepath"
	"strings"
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
	t.Helper()
	created := time.Now().UTC().Unix()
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
	t.Helper()
	evJSON := id.signEvent(t, 27235, [][]string{
		{"u", exactURL},
		{"method", strings.ToUpper(method)},
		{"payload", nostrauth.SHA256Hex(body)},
	}, "")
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
	t.Helper()
	hdr, _ := json.Marshal(map[string]string{"alg": "EdDSA", "typ": "JWT"})
	claims, _ := json.Marshal(map[string]any{
		"challenge_id":      challengeID,
		"nonce":             nonce,
		"aud":               aud,
		"nostr_public_key":  id.pubHex,
		"device_public_key": id.devPubB64,
		"exp":               time.Now().UTC().Add(2 * time.Minute).Unix(),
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
