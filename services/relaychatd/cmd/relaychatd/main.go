package main

import (
	"context"
	"crypto/sha256"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/huangyingting/relaychat/services/relaychatd/internal/db"
	"github.com/huangyingting/relaychat/services/relaychatd/internal/server"
)

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func parseFloatOr(raw string, fallback float64) float64 {
	if v, err := strconv.ParseFloat(strings.TrimSpace(raw), 64); err == nil {
		return v
	}
	return fallback
}

func parseIntOr(raw string, fallback int) int {
	if v, err := strconv.Atoi(strings.TrimSpace(raw)); err == nil {
		return v
	}
	return fallback
}

func main() {
	var (
		listenAddr = flag.String("listen", envOr("RELAYCHATD_LISTEN", "127.0.0.1:8787"), "HTTP listen address")
		dbPath     = flag.String("db", envOr("RELAYCHATD_DB", "./relaychatd.sqlite3"), "SQLite database path (or postgres:// DSN)")
		pgDSN      = flag.String("postgres-dsn", envOr("RELAYCHATD_POSTGRES_DSN", ""), "Optional PostgreSQL DSN (overrides --db when set)")
		blobDir    = flag.String("blob-dir", envOr("RELAYCHATD_BLOBS", "./blossom_blobs"), "Blossom ciphertext directory")
		publicURL  = flag.String("public-url", envOr("RELAYCHATD_PUBLIC_URL", ""), "Canonical public base URL for NIP-98 verification")
		sfuURL     = flag.String("sfu-url", envOr("RELAYCHATD_SFU_URL", "wss://sfu.relaychat.example"), "LiveKit SFU WebSocket URL")
		lkAPIURL   = flag.String("livekit-api-url", envOr("RELAYCHATD_LIVEKIT_API_URL", ""), "Optional LiveKit Twirp RoomService HTTP URL")
		lkKey      = flag.String("livekit-key", envOr("RELAYCHATD_LIVEKIT_KEY", "relaychat-livekit"), "LiveKit API key")
		lkSecret   = flag.String("livekit-secret", envOr("RELAYCHATD_LIVEKIT_SECRET", ""), "LiveKit API secret")
		fcmURL     = flag.String("fcm-endpoint", envOr("RELAYCHATD_FCM_ENDPOINT", ""), "Optional FCM HTTP v1 wake push endpoint")
		fcmToken   = flag.String("fcm-token", envOr("RELAYCHATD_FCM_TOKEN", ""), "Optional FCM HTTP v1 bearer token")
		apnsURL    = flag.String("apns-endpoint", envOr("RELAYCHATD_APNS_ENDPOINT", ""), "Optional APNs HTTP/2 wake push base URL")
		apnsToken  = flag.String("apns-token", envOr("RELAYCHATD_APNS_TOKEN", ""), "Optional APNs provider JWT bearer token")
		apnsTopic  = flag.String("apns-topic", envOr("RELAYCHATD_APNS_TOPIC", ""), "Optional APNs bundle topic")
		masterSeed = flag.String("master-key", envOr("RELAYCHATD_MASTER_KEY", ""), "At-rest AEAD key seed (empty generates ephemeral CSPRNG key)")
		relaysCSV  = flag.String("relays", envOr("RELAYCHATD_RELAYS", "wss://relay.damus.io,wss://nos.lol"), "Comma-separated bootstrap Nostr relays")
		rlRPS      = flag.Float64("rate-limit-rps", parseFloatOr(envOr("RELAYCHATD_RATE_LIMIT_RPS", "200"), 200), "Per-IP rate limit requests/sec (<0 disables)")
		rlBurst    = flag.Int("rate-limit-burst", parseIntOr(envOr("RELAYCHATD_RATE_LIMIT_BURST", "400"), 400), "Per-IP rate limit burst (<0 disables)")
		trustProxy = flag.Bool(
			"trust-proxy",
			strings.EqualFold(envOr("RELAYCHATD_TRUST_PROXY", envOr("RELAYCHATD_TRUST_PROXY_HEADERS", "false")), "true"),
			"Trust X-Forwarded-For and X-Forwarded-Proto headers from reverse proxy",
		)
		requireListAuth = flag.Bool(
			"blossom-require-list-auth",
			strings.EqualFold(envOr("RELAYCHATD_BLOSSOM_REQUIRE_LIST_AUTH", "false"), "true"),
			"Require BUD-11 t=list authorization on Blossom GET /list/{pubkey}",
		)
		nip05CSV = flag.String(
			"nip05-directory",
			envOr("RELAYCHATD_NIP05_DIRECTORY", ""),
			"Comma-separated team NIP-05 mappings (alice=<64hex>,bob=<64hex>)",
		)
		androidCert = flag.String(
			"android-cert-sha256",
			envOr("RELAYCHATD_ANDROID_CERT_SHA256", ""),
			"Optional Android signing certificate SHA-256 for /.well-known/assetlinks.json",
		)
		appleAppID = flag.String(
			"apple-app-id",
			envOr("RELAYCHATD_APPLE_APP_ID", ""),
			"Optional Apple TEAMID.io.relaychat.app for Universal Links",
		)
	)
	flag.Parse()

	nip05Dir := make(map[string]string)
	for _, entry := range strings.Split(*nip05CSV, ",") {
		if k, v, ok := strings.Cut(strings.TrimSpace(entry), "="); ok {
			if mk, mv := strings.ToLower(strings.TrimSpace(k)), strings.ToLower(strings.TrimSpace(v)); mk != "" && len(mv) == 64 {
				nip05Dir[mk] = mv
			}
		}
	}

	targetDSN := *dbPath
	if strings.TrimSpace(*pgDSN) != "" {
		targetDSN = strings.TrimSpace(*pgDSN)
	}
	store, err := db.Open(targetDSN)
	if err != nil {
		log.Fatalf("open database store: %v", err)
	}
	defer store.Close()

	var rels []string
	for _, r := range strings.Split(*relaysCSV, ",") {
		if t := strings.TrimSpace(r); t != "" {
			rels = append(rels, t)
		}
	}

	var masterKey [32]byte
	if trimmedSeed := strings.TrimSpace(*masterSeed); trimmedSeed != "" {
		if len(trimmedSeed) < 32 {
			log.Printf("WARN: RELAYCHATD_MASTER_KEY seed is shorter than 32 bytes (%d bytes); use at least 32 high-entropy bytes in production", len(trimmedSeed))
		}
		seedBytes := []byte(trimmedSeed)
		masterKey = sha256.Sum256(seedBytes)
		clear(seedBytes)
	} else {
		log.Printf("WARN: RELAYCHATD_MASTER_KEY not set; server will generate a fresh ephemeral CSPRNG master key")
	}
	for _, secretEnv := range []string{
		"RELAYCHATD_MASTER_KEY",
		"RELAYCHATD_LIVEKIT_SECRET",
		"RELAYCHATD_FCM_TOKEN",
		"RELAYCHATD_APNS_TOKEN",
		"RELAYCHATD_POSTGRES_DSN",
	} {
		_ = os.Unsetenv(secretEnv)
	}

	srv, err := server.New(store, server.Config{
		PublicBaseURL:             *publicURL,
		SFUURL:                    *sfuURL,
		LiveKitAPIURL:             *lkAPIURL,
		LiveKitAPIKey:             *lkKey,
		LiveKitSecret:             *lkSecret,
		FCMEndpoint:               *fcmURL,
		FCMBearerToken:            *fcmToken,
		APNsEndpoint:              *apnsURL,
		APNsAuthToken:             *apnsToken,
		APNsTopic:                 *apnsTopic,
		AtRestMasterKey:           masterKey,
		BlobDir:                   *blobDir,
		BootstrapRelays:           rels,
		RateLimitRPS:              *rlRPS,
		RateLimitBurst:            *rlBurst,
		TrustForwardedHeaders:     *trustProxy,
		RequireAuthForBlossomList: *requireListAuth,
		NIP05Directory:            nip05Dir,
		AndroidPackageCertSHA256:  *androidCert,
		AppleAppID:                *appleAppID,
	})
	clear(masterKey[:])
	if err != nil {
		log.Fatalf("init relaychatd server: %v", err)
	}
	if pruned, err := srv.PruneExpired(time.Now().UTC()); err != nil {
		log.Printf("initial prune expired rows error: %v", err)
	} else if pruned > 0 {
		log.Printf("initial startup sweep pruned %d expired rows", pruned)
	}

	ln, err := net.Listen("tcp", *listenAddr)
	if err != nil {
		log.Fatalf("listen %s: %v", *listenAddr, err)
	}
	httpServer := &http.Server{
		Handler:           srv,
		MaxHeaderBytes:    64 << 10,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       60 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	sigCtx, stopSignals := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stopSignals()

	go func() {
		ticker := time.NewTicker(5 * time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-sigCtx.Done():
				return
			case <-ticker.C:
				if pruned, err := srv.PruneExpired(time.Now().UTC()); err != nil {
					log.Printf("prune expired rows error: %v", err)
				} else if pruned > 0 {
					log.Printf("pruned %d expired rows", pruned)
				}
			}
		}
	}()

	go func() {
		log.Printf("relaychatd listening on http://%s", ln.Addr().String())
		if strings.TrimSpace(*publicURL) != "" {
			provURI := srv.ProvisionURI(*publicURL)
			log.Printf("================================================================")
			log.Printf("RelayChat 1-Scan Provisioning URI: %s", provURI)
			log.Printf("RelayChat HTTPS Invite Page      : %s/invite", strings.TrimRight(*publicURL, "/"))
			log.Printf("RelayChat Team NIP-05 Directory  : %s/.well-known/nostr.json", strings.TrimRight(*publicURL, "/"))
			log.Printf("================================================================")
		}
		if err := httpServer.Serve(ln); err != nil && err != http.ErrServerClosed {
			log.Fatalf("serve: %v", err)
		}
	}()

	<-sigCtx.Done()
	log.Printf("shutting down relaychatd gracefully...")

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpServer.Shutdown(ctx); err != nil {
		log.Printf("graceful shutdown error: %v", err)
	}
}
