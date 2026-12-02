package nostrauth

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"

	"github.com/btcsuite/btcd/btcec/v2/schnorr"
)

const (
	MaxAuthHeaderBytes = 16 * 1024
	MaxEventTags       = 64
)

var (
	ErrUnauthorized    = errors.New("unauthorized")
	ErrReplay          = errors.New("replay_detected")
	ErrInvalidProof    = errors.New("invalid_proof")
	ErrCipherIntegrity = errors.New("cipher_integrity_failed")
)

type NostrEvent struct {
	ID        string     `json:"id"`
	PubKey    string     `json:"pubkey"`
	CreatedAt int64      `json:"created_at"`
	Kind      int        `json:"kind"`
	Tags      [][]string `json:"tags"`
	Content   string     `json:"content"`
	Sig       string     `json:"sig"`
}

func SHA256Bytes(data []byte) [32]byte {
	return sha256.Sum256(data)
}

func SHA256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func RandomTokenBase64URL(numBytes int) (string, [32]byte, error) {
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", [32]byte{}, err
	}
	tok := base64.RawURLEncoding.EncodeToString(buf)
	return tok, sha256.Sum256([]byte(tok)), nil
}

func decodeBase64Flexible(s string) ([]byte, error) {
	trimmed := strings.TrimSpace(s)
	for _, enc := range []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	} {
		if b, err := enc.DecodeString(trimmed); err == nil {
			return b, nil
		}
	}
	return nil, ErrUnauthorized
}

func decodeSingleJSONObject(raw []byte, dst any, strictFields bool) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	if strictFields {
		dec.DisallowUnknownFields()
	}
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if dec.More() {
		return ErrUnauthorized
	}
	return nil
}

func hasControlChars(s string) bool {
	for _, r := range s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			return true
		}
	}
	return false
}

func isLowerOrUpperHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

func ParseAndVerifyNostrEvent(authHeader string) (*NostrEvent, error) {
	if len(authHeader) == 0 || len(authHeader) > MaxAuthHeaderBytes {
		return nil, ErrUnauthorized
	}
	parts := strings.SplitN(strings.TrimSpace(authHeader), " ", 2)
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Nostr") {
		return nil, ErrUnauthorized
	}
	rawJSON, err := decodeBase64Flexible(parts[1])
	if err != nil || len(rawJSON) == 0 || len(rawJSON) > MaxAuthHeaderBytes {
		return nil, ErrUnauthorized
	}
	var ev NostrEvent
	if err := decodeSingleJSONObject(rawJSON, &ev, false); err != nil {
		return nil, ErrUnauthorized
	}
	if ev.Kind < 0 || ev.Kind > 65535 || ev.CreatedAt <= 0 || ev.CreatedAt > (1<<40) || len(ev.Content) > 4096 {
		return nil, ErrUnauthorized
	}
	if len(ev.Tags) > MaxEventTags {
		return nil, ErrUnauthorized
	}
	for _, tag := range ev.Tags {
		if len(tag) > 16 {
			return nil, ErrUnauthorized
		}
		for _, elem := range tag {
			if len(elem) > 4096 {
				return nil, ErrUnauthorized
			}
		}
	}
	ev.PubKey = strings.ToLower(strings.TrimSpace(ev.PubKey))
	ev.ID = strings.ToLower(strings.TrimSpace(ev.ID))
	ev.Sig = strings.ToLower(strings.TrimSpace(ev.Sig))

	pkBytes, err := hex.DecodeString(ev.PubKey)
	if err != nil || len(pkBytes) != 32 {
		return nil, ErrUnauthorized
	}
	idBytes, err := hex.DecodeString(ev.ID)
	if err != nil || len(idBytes) != 32 {
		return nil, ErrUnauthorized
	}
	sigBytes, err := hex.DecodeString(ev.Sig)
	if err != nil || len(sigBytes) != 64 {
		return nil, ErrUnauthorized
	}

	canonical, err := serializeCanonicalEvent(&ev)
	if err != nil {
		return nil, ErrUnauthorized
	}
	recomputed := sha256.Sum256(canonical)
	if !bytes.Equal(recomputed[:], idBytes) {
		return nil, ErrUnauthorized
	}

	pubKey, err := schnorr.ParsePubKey(pkBytes)
	if err != nil {
		return nil, ErrUnauthorized
	}
	sig, err := schnorr.ParseSignature(sigBytes)
	if err != nil {
		return nil, ErrUnauthorized
	}
	if !sig.Verify(recomputed[:], pubKey) {
		return nil, ErrUnauthorized
	}
	return &ev, nil
}

func serializeCanonicalEvent(ev *NostrEvent) ([]byte, error) {
	tags := ev.Tags
	if tags == nil {
		tags = [][]string{}
	}
	arr := []any{0, ev.PubKey, ev.CreatedAt, ev.Kind, tags, ev.Content}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(arr); err != nil {
		return nil, err
	}
	out := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	return out, nil
}

func uniqueTagValue(tags [][]string, key string) (string, bool, bool) {
	var val string
	found := false
	for _, t := range tags {
		if len(t) >= 1 && t[0] == key {
			if len(t) < 2 || found {
				return "", found, true
			}
			val = t[1]
			found = true
		}
	}
	return val, found, false
}

// VerifyNIP98 verifies kind 27235, exact URL, exact HTTP method, |now - created_at| <= 60s,
// absence of duplicate critical tags, and mandatory SHA-256 payload binding over exact request body bytes.
func VerifyNIP98(authHeader, exactURL, method string, body []byte, now time.Time) (*NostrEvent, error) {
	ev, err := ParseAndVerifyNostrEvent(authHeader)
	if err != nil {
		return nil, err
	}
	if ev.Kind != 27235 {
		return nil, ErrUnauthorized
	}
	diff := now.Unix() - ev.CreatedAt
	if diff < -60 || diff > 60 {
		return nil, ErrUnauthorized
	}
	uTag, ok, dup := uniqueTagValue(ev.Tags, "u")
	if dup || !ok || uTag != exactURL {
		return nil, ErrUnauthorized
	}
	mTag, ok, dup := uniqueTagValue(ev.Tags, "method")
	if dup || !ok || !strings.EqualFold(mTag, method) {
		return nil, ErrUnauthorized
	}
	pTag, ok, dup := uniqueTagValue(ev.Tags, "payload")
	if dup {
		return nil, ErrUnauthorized
	}
	if ok && !isLowerOrUpperHex64(pTag) {
		return nil, ErrUnauthorized
	}
	if len(body) > 0 {
		if !ok || !strings.EqualFold(pTag, SHA256Hex(body)) {
			return nil, ErrUnauthorized
		}
	} else if ok && !strings.EqualFold(pTag, SHA256Hex(body)) {
		return nil, ErrUnauthorized
	}
	return ev, nil
}

// VerifyBUD11 verifies Blossom kind 24242 authorization scoped to action, server origin, expiration,
// absence of duplicate critical tags, and optional sha256.
func VerifyBUD11(authHeader, expectedAction, expectedOrigin, expectedSHA256 string, now time.Time) (*NostrEvent, error) {
	ev, err := ParseAndVerifyNostrEvent(authHeader)
	if err != nil {
		return nil, err
	}
	if ev.Kind != 24242 {
		return nil, ErrUnauthorized
	}
	if ev.CreatedAt > now.Unix()+300 || ev.CreatedAt < now.Unix()-86400 {
		return nil, ErrUnauthorized
	}
	if tTag, ok, dup := uniqueTagValue(ev.Tags, "t"); dup || !ok || tTag != expectedAction {
		return nil, ErrUnauthorized
	}
	expStr, ok, dup := uniqueTagValue(ev.Tags, "expiration")
	if dup || !ok {
		return nil, ErrUnauthorized
	}
	expUnix, err := strconv.ParseInt(strings.TrimSpace(expStr), 10, 64)
	if err != nil || expUnix <= now.Unix() || expUnix > now.Unix()+86400 {
		return nil, ErrUnauthorized
	}
	srv, srvPresent, srvDup := uniqueTagValue(ev.Tags, "server")
	if srvDup {
		return nil, ErrUnauthorized
	}
	if srvPresent {
		cleanSrv := strings.TrimSpace(srv)
		if cleanSrv == "" {
			return nil, ErrUnauthorized
		}
		if expectedOrigin != "" && !strings.EqualFold(strings.TrimRight(cleanSrv, "/"), strings.TrimRight(expectedOrigin, "/")) {
			return nil, ErrUnauthorized
		}
	}
	seenX := map[string]struct{}{}
	xMatched := false
	hasX := false
	for _, tag := range ev.Tags {
		if len(tag) >= 1 && tag[0] == "x" {
			if len(tag) < 2 {
				return nil, ErrUnauthorized
			}
			normX := strings.ToLower(strings.TrimSpace(tag[1]))
			rawX, err := hex.DecodeString(normX)
			if err != nil || len(rawX) != 32 {
				return nil, ErrUnauthorized
			}
			if _, dupX := seenX[normX]; dupX {
				return nil, ErrUnauthorized
			}
			seenX[normX] = struct{}{}
			hasX = true
			if expectedSHA256 != "" && strings.EqualFold(normX, expectedSHA256) {
				xMatched = true
			}
		}
	}
	if expectedSHA256 != "" && (!hasX || !xMatched) {
		return nil, ErrUnauthorized
	}
	return ev, nil
}

type DeviceJWSClaims struct {
	ChallengeID     string `json:"challenge_id"`
	Nonce           string `json:"nonce"`
	Aud             string `json:"aud"`
	NostrPublicKey  string `json:"nostr_public_key"`
	DevicePublicKey string `json:"device_public_key"`
	Exp             int64  `json:"exp"`
}

func DecodeEd25519PublicKey(pubB64URL string) (ed25519.PublicKey, error) {
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimSpace(pubB64URL))
	if err != nil || len(raw) != ed25519.PublicKeySize {
		return nil, ErrInvalidProof
	}
	allZero := true
	identityPoint := raw[0] == 1
	for i, b := range raw {
		if b != 0 {
			allZero = false
			if i > 0 {
				identityPoint = false
			}
		}
	}
	if allZero || identityPoint {
		return nil, ErrInvalidProof
	}
	return ed25519.PublicKey(raw), nil
}

func VerifyDeviceProofJWS(
	jwsCompact string,
	expectedPubB64 string,
	expectedChallengeID string,
	expectedNonceDigest [32]byte,
	expectedAudience string,
	expectedNostrPubHex string,
	now time.Time,
) error {
	trimmedJWS := strings.TrimSpace(jwsCompact)
	if len(trimmedJWS) == 0 || len(trimmedJWS) > 4096 {
		return ErrInvalidProof
	}
	pubKey, err := DecodeEd25519PublicKey(expectedPubB64)
	if err != nil {
		return err
	}
	parts := strings.Split(trimmedJWS, ".")
	if len(parts) != 3 {
		return ErrInvalidProof
	}
	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return ErrInvalidProof
	}
	var hdr struct {
		Alg  string   `json:"alg"`
		Typ  string   `json:"typ,omitempty"`
		Crit []string `json:"crit,omitempty"`
	}
	if err := decodeSingleJSONObject(headerBytes, &hdr, false); err != nil || hdr.Alg != "EdDSA" || len(hdr.Crit) > 0 {
		return ErrInvalidProof
	}
	if hdr.Typ != "" {
		normTyp := strings.ToUpper(strings.TrimSpace(hdr.Typ))
		if normTyp != "JWT" && normTyp != "JWS" && normTyp != "DEVICE-PROOF+JWT" {
			return ErrInvalidProof
		}
	}
	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(sigBytes) != ed25519.SignatureSize {
		return ErrInvalidProof
	}
	signingInput := parts[0] + "." + parts[1]
	if !ed25519.Verify(pubKey, []byte(signingInput), sigBytes) {
		return ErrInvalidProof
	}
	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ErrInvalidProof
	}
	var claims DeviceJWSClaims
	if err := decodeSingleJSONObject(payloadBytes, &claims, false); err != nil {
		return ErrInvalidProof
	}
	if claims.ChallengeID != expectedChallengeID || len(claims.Nonce) < 16 || len(claims.Nonce) > 256 {
		return ErrInvalidProof
	}
	nonceSum := sha256.Sum256([]byte(claims.Nonce))
	if !hmac.Equal(nonceSum[:], expectedNonceDigest[:]) {
		return ErrInvalidProof
	}
	if claims.Aud != expectedAudience {
		return ErrInvalidProof
	}
	if !strings.EqualFold(claims.NostrPublicKey, expectedNostrPubHex) {
		return ErrInvalidProof
	}
	if claims.DevicePublicKey == "" || claims.DevicePublicKey != expectedPubB64 {
		return ErrInvalidProof
	}
	if claims.Exp <= now.Unix() || claims.Exp > now.Unix()+600 {
		return ErrInvalidProof
	}
	return nil
}

// SealGCM encrypts sensitive at-rest fields (push tokens, cached idempotent responses) with AES-256-GCM.
func SealGCM(key [32]byte, aad, plaintext []byte) ([]byte, error) {
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	ct := aead.Seal(nil, nonce, plaintext, aad)
	out := make([]byte, 0, len(nonce)+len(ct))
	out = append(out, nonce...)
	out = append(out, ct...)
	return out, nil
}

func OpenGCM(key [32]byte, aad, blob []byte) ([]byte, error) {
	block, err := aes.NewCipher(key[:])
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	if len(blob) < aead.NonceSize()+aead.Overhead() {
		return nil, ErrCipherIntegrity
	}
	nonce := blob[:aead.NonceSize()]
	ct := blob[aead.NonceSize():]
	pt, err := aead.Open(nil, nonce, ct, aad)
	if err != nil {
		return nil, ErrCipherIntegrity
	}
	return pt, nil
}

// MintLiveKitJWT issues a short-lived (<=60s) scoped LiveKit HS256 JWT.
// Media encryption keys NEVER enter this token or service.
func MintLiveKitJWT(apiKey, apiSecret, roomID, participantID string, ttlSeconds int, now time.Time) (string, error) {
	cleanKey := strings.TrimSpace(apiKey)
	cleanRoom := strings.TrimSpace(roomID)
	cleanParticipant := strings.TrimSpace(participantID)
	if cleanKey == "" || len(cleanKey) > 128 || hasControlChars(cleanKey) ||
		len(apiSecret) < 16 || hasControlChars(apiSecret) ||
		cleanRoom == "" || len(cleanRoom) > 128 || hasControlChars(cleanRoom) ||
		cleanParticipant == "" || len(cleanParticipant) > 128 || hasControlChars(cleanParticipant) {
		return "", errors.New("invalid LiveKit JWT parameters")
	}
	if ttlSeconds < 1 || ttlSeconds > 60 {
		ttlSeconds = 60
	}
	jti, _, err := RandomTokenBase64URL(16)
	if err != nil {
		return "", err
	}
	hdrJSON, err := json.Marshal(map[string]string{"alg": "HS256", "typ": "JWT"})
	if err != nil {
		return "", err
	}
	claims := map[string]any{
		"iss": cleanKey,
		"sub": cleanParticipant,
		"jti": jti,
		"iat": now.Unix(),
		"nbf": now.Unix(),
		"exp": now.Add(time.Duration(ttlSeconds) * time.Second).Unix(),
		"video": map[string]any{
			"room":                 cleanRoom,
			"roomJoin":             true,
			"roomAdmin":            false,
			"canPublish":           true,
			"canSubscribe":         true,
			"canUpdateOwnMetadata": false,
		},
	}
	claimsJSON, err := json.Marshal(claims)
	if err != nil {
		return "", err
	}
	signingInput := base64.RawURLEncoding.EncodeToString(hdrJSON) + "." + base64.RawURLEncoding.EncodeToString(claimsJSON)
	mac := hmac.New(sha256.New, []byte(apiSecret))
	mac.Write([]byte(signingInput))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return signingInput + "." + sig, nil
}

// MintLiveKitAdminJWT issues a short-lived (<=60s) server-side LiveKit RoomService HS256 JWT
// scoped exclusively to room administration (RemoveParticipant / DeleteRoom) for a single room.
func MintLiveKitAdminJWT(apiKey, apiSecret, roomID string, ttlSeconds int, now time.Time) (string, error) {
	cleanKey := strings.TrimSpace(apiKey)
	cleanRoom := strings.TrimSpace(roomID)
	if cleanKey == "" || len(cleanKey) > 128 || hasControlChars(cleanKey) ||
		len(apiSecret) < 16 || hasControlChars(apiSecret) ||
		cleanRoom == "" || len(cleanRoom) > 128 || hasControlChars(cleanRoom) {
		return "", errors.New("invalid LiveKit admin JWT parameters")
	}
	if ttlSeconds < 1 || ttlSeconds > 60 {
		ttlSeconds = 30
	}
	jti, _, err := RandomTokenBase64URL(16)
	if err != nil {
		return "", err
	}
	hdrJSON, err := json.Marshal(map[string]string{"alg": "HS256", "typ": "JWT"})
	if err != nil {
		return "", err
	}
	claims := map[string]any{
		"iss": cleanKey,
		"jti": jti,
		"iat": now.Unix(),
		"nbf": now.Unix(),
		"exp": now.Add(time.Duration(ttlSeconds) * time.Second).Unix(),
		"video": map[string]any{
			"room":       cleanRoom,
			"roomAdmin":  true,
			"roomCreate": true,
		},
	}
	claimsJSON, err := json.Marshal(claims)
	if err != nil {
		return "", err
	}
	signingInput := base64.RawURLEncoding.EncodeToString(hdrJSON) + "." + base64.RawURLEncoding.EncodeToString(claimsJSON)
	mac := hmac.New(sha256.New, []byte(apiSecret))
	mac.Write([]byte(signingInput))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return signingInput + "." + sig, nil
}
