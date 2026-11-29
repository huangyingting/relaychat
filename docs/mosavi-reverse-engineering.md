# Mosavi Android technical dossier

## Scope and conclusion

This is an independently written static-analysis dossier for the official Mosavi
1.9.4 Android APK. It describes recovered interfaces and observable client
behavior, not recovered server source or a licensed copy of Mosavi.

**Mosavi is a hybrid system:** native Android UI, Nostr identities/events,
custom backend-managed groups and channels, an encrypted HTTP/WebSocket
transport, centralized call orchestration, Stream Video/WebRTC, multipart
object storage, push notifications, and wallet/social modules.

0xchat is a practical development bootstrap, **not a drop-in Mosavi protocol
implementation**. Its NIP-17 direct messages differ from the kind-4 direct
message constructor observed in Mosavi. Mosavi's group event layering and
backend key-management APIs must not be assumed compatible with 0xchat groups.

The static research phase establishes enough architecture and contracts to
start an independent implementation. **A full behavioral recovery is not
complete:** there is no device execution, traffic capture, backend source,
native-code decompilation, or verified cross-client interoperability.

## Artifact and analysis coverage

| Item | Observed value |
| --- | --- |
| Official APK | `https://download.mosavi.io/original_apk/mosavi_1.9.4.apk` |
| SHA-256 | `e9101ea0e641e291025949284a0db5602e42da99cd03faf0f16cddc5001a2ed5` |
| Size | 44,893,339 bytes |
| Package | `io.mosavi.android` |
| Release | 1.9.4; version code 111 |
| Android SDK | minimum 26; target 36 |
| Launcher | `com.freefromcoltd.moss.MainActivity` |
| Packaged native ABI | `arm64-v8a` |
| DEX files | 3 |
| DEX inventory | 20,975 classes; 115,523 methods |
| JADX | 1.5.7; 18,780 Java output files |
| Default decompilation | 242 reported errors |
| Manifest components | 121 activities, 18 receivers, 24 services, 10 providers |
| Recovered Retrofit contracts | 154 application; 10 third-party Crowdin |
| Model inventory | 703 recovered class schemas |
| Native metadata inventory | 15 ELF libraries |

Nested classes and compiler-generated classes explain why DEX class counts and
Java file counts differ. Decompiled Java is a reconstruction, not the original
Kotlin source. Default-mode errors do not mean every affected method is
unreadable; simplified instruction output recovered the critical WebSocket
parser. Conversely, a successful decompilation does not establish correctness.

The JSON reports contain the complete exported inventories and evidence
locations. Signing-scheme flags and certificate fingerprints are recorded in
`research/mosavi-1.9.4.json`; ELF hashes, dependencies, and JNI export names in
`research/mosavi-native.json`.

All source citations below are relative to the local JADX `sources` directory,
unless explicitly marked as resource or simplified output. Decompiled source,
the APK, decoded assets, configuration credentials, and artwork remain outside
this repository. Line numbers apply to this exact APK/tool output.

## Architecture and dependencies

```mermaid
flowchart TD
    UI[Android UI: inbox/contact/groups/calls/media/settings/wallet]
    SDK[SDK: identity/events/models/repositories]
    DB[WCDB databases and MMKV preferences]
    KS[Android Keystore: account-secret protection]
    WS[Application WebSocket and event query API]
    API[Encrypted REST and custom application APIs]
    GROUP[Backend group membership and key-version service]
    CALL[Call orchestration service]
    MEDIA[Stream Video and WebRTC]
    UPLOAD[Multipart upload and encrypted media streaming]
    PUSH[FCM and push service]
    UI --> SDK
    SDK --> DB
    SDK --> KS
    SDK --> WS
    SDK --> API
    API --> GROUP
    API --> CALL
    CALL --> MEDIA
    SDK --> UPLOAD
    SDK --> PUSH
```

Named modules include sdk, home, contact, groups/channels, call, media_preview,
login, migration, moments, my/settings, office_account, search, proxy, team,
toolkit, telemetry_trace, and wallet. UI presence is not proof that every
feature is enabled for every account or deployment.

Packaged dependency metadata identifies Stream Video Android 1.35.0,
Stream WebRTC 145.19.0, Firebase Messaging 25.0.1, WCDB 2.1.15, MMKV 1.3.16,
lazysodium-android 5.2.0, secp256k1 JNI 0.23.0, OkHttp 5.4.0,
Retrofit 3.0.0, Compose Material3 1.4.0, and Sentry 8.33.0.
Crowdin and PostHog identifiers also occur. These observations alone do not
prove active telemetry, call encryption guarantees, or data-retention policy.

## Configuration and deployment

The packaged `assets/env_data.json` resembles a message-list envelope rather
than a plain environment file. The first message's JSON `hex` field actually
contains Base64 ciphertext. `jm/d.java:120-190` decrypts it as AES-CBC and
deserializes `EnvConfig`. The app-specific provider in `fm/s.java:75-86`
derives its AES key with SHA-256 and supplies a 16-byte zero IV. Parameter
values are intentionally not exported.

The decoded packaged snapshot is environment `prod`, version 200:

| Purpose | Packaged host or origin |
| --- | --- |
| Base host | `fenneltable.win` |
| Overseas base host | `mosavi.io` |
| Alternate base hosts | `talonfold.men`, `lavenderpaddock.win`, `drifttower.men` |
| Configuration nodes | Three AWS API Gateway origins in `ap-northeast-1` |
| Configured special event-kind list | `[39303]` |

The special-kind list is **not** a list of all supported event kinds.
`research/mosavi-environment.json` includes sanitized node origins and only
presence flags for API/client/wallet/file-salt fields.

`fm/w.java:60-170` rejects stale environment versions, updates cached
configuration, handles foreground refresh, and accepts domain changes only
from the configured domain list. Thus packaged endpoints are a snapshot,
not proof of the endpoints used by a current account.

Production network policy disables cleartext traffic:
resource `res/xml/network_security_config_prod.xml`.
This is not a complete TLS or certificate-pinning audit.

## Identity, event IDs, signatures, and transport

The event envelope has `id`, `pubkey`, `created_at`, `kind`, `tags`, `content`,
and `sig`. `Event.java:412-422` computes the ID by hashing the serialized
array `[0,pubkey,createdAt,kind,tags,content]` with SHA-256.
Signing delegates through `tm/d.java:20-24` to the secp256k1 implementation.

`Event.java:1104-1130` exposes two distinct checks:
`hasValidIdAndSignature` recomputes the ID and checks the signature;
`hasVerifiedSignature` verifies the supplied signature against the supplied ID.
The simplified WebSocket parser calls the latter before dispatching `EVENT`.
This observation does not establish whether all downstream paths also
recompute IDs.

The parser recognizes `EVENT`, `EOSE`, `AUTH`, `OK`, `NOTICE`, and `CLOSED`.
The recovered `AUTH` branch receives a challenge string but does not by
itself establish a complete NIP-42 response flow.
Evidence: local simplified output `pm-c-simple.java:370-438`;
the default `pm/c.java` string-message method was not fully reconstructed.

`pm/d.java:67-115` manages a current WebSocket, rejects stale socket callbacks,
supports a debug endpoint override, and configures a 45-second ping interval.
`pm/c.java:138-170` decrypts binary frames with an application session AES key
using AES-CBC and an IV derived from the first 16 key bytes, then dispatches
the resulting text.

HTTP has a separate content-encryption layer. `mm/f.java:618-644` generates
a request AES key, wraps it using NIP-44 and a configured peer public key,
places the wrapped key in `x-content-ek`, and encrypts the body with AES-CBC.
Some routes are excluded from this wrapper, including multipart-upload
control and WebSocket paths (`mm/f.java:65`).
The interceptor also contains wallet-specific HMAC-SHA256 request signing,
timestamp, PIN, and MFA handling (`mm/f.java:343-375`).

These are application/server transport mechanisms, **not automatically
end-to-end message encryption**. A clone needs its own service configuration
and authorization model; recovered credentials must not be used.

## Direct messages and encryption

`Event.java:216-250` constructs direct messages with kind **4**, NIP-04
encryption, recipient and custom message tags. A burn variant uses kind 1404.
Gift wrapping exists elsewhere, but this constructor is not standard NIP-17.
Runtime selection of every possible message path has not been verified.

`qm/a.java` implements the familiar NIP-04 shape:
secp256k1 ECDH x-coordinate, AES-CBC/PKCS5Padding, random 16-byte IV, and
`Base64(ciphertext)?iv=Base64(iv)`.
A decryption wrapper may return original content on failure; our independent
implementation should instead return an explicit failure.

`qm/b.java:240-365` implements NIP-44-v2-style encryption using ECDH,
HKDF/HMAC-SHA256, a random 32-byte nonce, ChaCha20 IETF, and a MAC over
nonce plus ciphertext. Expanded material comprises a 32-byte cipher key,
12-byte nonce, and 32-byte MAC key.

The payload begins with version byte 2, followed by nonce, ciphertext,
and a trailing 32-byte MAC (`rv/c.java:410-427`).
In addition to a two-byte plaintext-length path up to 65,535 bytes,
the implementation has a **custom four-byte length extension** up to
4,194,304 bytes. Do not assume this extension interoperates with ordinary
NIP-44 implementations or adopt it without independent specification/tests.

## Groups, keys, and authority

Group messaging is a custom layered protocol:

```mermaid
flowchart LR
    R[Unsigned inner event: kind 3042 or burn 3048]
    B[Encrypted signed bridge: kind 13]
    G[Encrypted gift wrapper: kind 1059]
    R -->|NIP-44| B
    B -->|NIP-44; wrapper keypair| G
```

The group constructor makes an unsigned inner event with group/recipient,
message-type, and nonce tags, then encrypts it into a bridge.
`Event.java:299-340` and `158-165` establish these steps;
gift-wrapper constructors appear at `262-280` and `445-462`.
Ephemeral wrapper key generation is observed, but standard NIP-59 timestamp
randomization and all fan-out paths are not verified.

Key-management schemas distinguish group generation keys, metadata keys,
member-encrypted keys, versions, owners, admins, and join-review settings:

| Model | Important fields |
| --- | --- |
| `GroupCreateReq` | seed, genPubkey, memberGenkeyList, metadata, eventList |
| `GroupMemberUpdateReq` | genPubkey, memberGenkeyList, metadata, versionNumber, eventList |
| `GroupMetadataUpdateReq` | name, notice, picture, metadataEncryptPubkey, encryptedGenkeyWithClientKey, requireReview, burnAfterRead, versionNumber, eventList |
| `GroupGenerateKey` | createdAt, decryptType, encryptPubkey, encryptedSessionKey |
| `GroupSyncDataRes` | groupId, owner, adminList, memberList, genkeyList, metadata, versionNumber |

`GroupGenerateKeyDecryptType.java:11-13` defines USER=0 and CLIENT=1.
`oh/o3.java:261-280` tries user-key decryption and configured client-key
fallbacks for generation keys. `yi/g0.java:110-149` contains a join flow
that decrypts a member key using the configured client key, re-encrypts it,
and uploads a versioned join key. `oh/o3.java:508-525` persists recovered
generation-key versions in `group_key`.

These observed client-key fallback paths mean that user-key presence alone
does not establish exclusive user control of every group secret. They should
not be carried into our design without an explicit trust model.

The 25 group APIs cover create, sync, metadata changes, add/remove/invite/quit,
generation-key updates and lists, admins, ownership transfer, review requests,
notices, upgrade, and disband. Examples:

```text
POST /v1/groups/create
POST /v1/groups/{groupId}/sync
POST /v1/groups/{groupId}/metadata/update
POST /v1/groups/{groupId}/genkey/update
POST /v1/groups/{groupId}/member/remove
POST /v1/groups/{groupId}/member/join/genkey
POST /v1/groups/{groupId}/admin/add
GET  /v1/groups/{groupId}/joinRequests
```

Evidence: `fh/h.java` and the complete API inventory.
Server-side authorization, atomic version checks, removed-member guarantees,
and the full key-rotation state machine cannot be recovered from request
schemas alone.

## Channels, message types, deletion, and disappearing messages

`Event.java:184-213` constructs custom kind-4001 channel messages with plaintext
content and message/quote/nonce/extra tags. Do not describe these as private
encrypted groups.

Observed event kinds include:

| Purpose | Kind |
| --- | --- |
| DM / burn DM | 4 / 1404 |
| Bridge / gift wrapper / deletion | 13 / 1059 / 5 |
| Group / burn group | 3042 / 3048 |
| Channel | 4001 |
| Direct / group call | 104 / 1004 |
| Friendship / extra profile / realtime relays | 39301 / 39302 / 39303 |
| Burn configuration | 39306 |
| Moments post / reply / like | 3001 / 3002 / 3003 |
| Transfer / transfer state | 106 / 32042 |
| Group transfer / red-packet claim | 3049 / 3050 |
| Backend group burn / server message | 1405 / 90001 |

Evidence: `Event.java:489-514`.

`MessageType.java:12-36` defines text=1, image=2, video=3, contact card=4,
group card=5, voice=6, call=7, emoji=8, recall=9, group notification=10,
file=11, group call=12, transfer=13, official article=14,
official account=15, red packet=16, random red packet=17,
channel card=18, team text=20, and several greeting/status hints at 101-107.

Custom tag names include `msg_type`, `extra`, `quote`, `seed`, `owner`,
`preGenPubkey`, `challenge`, `disappearing`, `ttl`, `version`, `fallback`,
`replace`, and `chat_type` (`TagType.java:11-28`).
Deletion can reference wrapper and rumor IDs (`Event.java:404-410`).
Such deletion requests and expiry metadata do not guarantee erasure from
other devices, caches, or relays.

## Attachments and streaming media

Multipart upload APIs are `api/v2/upload/init`, `/check`, and `/complete`
(`ik/a.java`). Init supplies file ID/name/size, part size, and content type.
The response supplies upload ID, object key, part size/count, presigned URLs,
and completed parts. Completion returns object key/path. This supports
resumption using presigned object-storage parts.

The encrypted-media implementation uses AES-GCM with a 32-byte file key.
Its 32-byte header is:

| Offset | Encoding |
| --- | --- |
| 0 | version byte, observed version 1 |
| 1-4 | chunk-size integer |
| 5-8 | chunk-count integer |
| 9-16 | plaintext-size long |
| 17-28 | 12-byte base nonce |
| 29-31 | reserved bytes |

Java `ByteBuffer` default byte order is big-endian.
Each chunk's nonce XORs its 32-bit index into the final four base-nonce
bytes. Ciphertext carries the GCM authentication tag. The helper also
implements HKDF-style HMAC-SHA256 derivation for file nonces and a
salted SHA-256 file-ID scheme. Values of deployment salts are excluded.

Evidence: `kn/m.java:50-179`, `pk/l.java:128-177`, `331-337`, `365-366`.
The media data source supports range-based chunk fetch/decrypt and
plaintext seeking. `MessageExtra` carries file key/name/size/hash, dimensions,
duration, cover, thumbnail, previews, and mention metadata.

Not every image, thumbnail, cache, or legacy attachment path has been proven
to use the same encryption format.

## Calls and push notifications

The recovered call service is rooted at `/chat-callsvc-stream/api/v1/calls`.
It exposes create, active, accept, end, invite, and joined-hint operations
(`bi/a.java`). This is not ordinary Nostr relay signaling alone.

`CreateCallRequest` carries conversationId, chatType, isVideo, and invitees.
`CallCredentialResponse` includes callId, token, mediaConfig, state,
stateVersion, joinDeadlineAt, members, busyMembers, and incompatibleMembers.
Snapshots additionally contain caller/callee/group/conversation information,
ring/invite/creating/grace deadlines and end reason.
The service token and media configuration feed the packaged Stream stack;
their existence does not prove end-to-end media encryption.

`CallApp.java:40-109` subscribes to application WebSocket downstream events
and push notifications per identity, registers telecom/notification channels,
and reacts to lifecycle/screen/deadline signals.
Our own service needs versioned, idempotent call state and synchronized
invite/ring/join deadlines, not merely a WebRTC video widget.

Push APIs include deleteToken, upsertMute, upsertUserProfile, and pushMessage
(`jh/a.java`). Token schemas include FCM/APNs fields. Push-message models can
carry event/eventId, chat identity/type, sender, message kind/type, extras,
members, mentions, ring flags, and VoIP data. Schema fields alone cannot
establish what production payloads expose.

## Persistence, key storage, and migration

Recovered schema tables are:

```text
message, chat, chat_metadata, contact, contact_tag, contact_relation_ship,
user_metadata, server_metadata, group_key, group_metadata, group_member,
group_msg_ext, group_apply_info, channel_metadata, channel_member,
deleted_event, tasks, search_message, search_contact, search_contact_py,
moments_interaction
```

Message records include both encrypted content and plaintext, routing IDs,
kind/type/state, temporary IDs, timestamps, expiry/burn state, and
compatibility flags. Group-key records include private keys and versions.
Plaintext model fields **do not imply unencrypted database files**.

`um/e.java:269-300` creates account and search databases and conditionally
passes supplied secret bytes to WCDB's cipher-key setter.
`Database.java:341-342` maps the obfuscated call to native `setCipherKey`
with a 4096-byte page-size parameter. Account-specific MMKV storage also
accepts a supplied secret. The exact production secret derivation and every
legacy/debug/spam/cache database's protection remain unverified.

Account private keys have a separate Android Keystore path:
`e90/b.java:339-354` encrypts a secret with AES-GCM, uses the account public
key as associated data, and stores ciphertext/IV in
`moss_user_secret_store` SharedPreferences.
`oh/m5.java:268-300` decrypts using alias `moss.user.secret.master_key`.
`km/a.java` creates/caches a 256-bit AES-GCM Android Keystore key and handles
invalidation. `oh/m5.java:382-389` removes secrets from serialized account
records after a successful protected-store write.

Fallback/invalidation behavior, historical account migrations, user backups,
search caches, crash logs, and lock-screen integration need device-level
verification before making an at-rest protection claim.

## Navigation, platform integration, and full API surface

`RouterActivity` handles custom sync, VIEW, SEND, and SEND_MULTIPLE intents.
The manifest inventory records exact exported flags, action names, scheme
references, provider permissions, and foreground-service types.
Resource qualifiers include app and library locales; their presence is not
a confirmed list of fully translated supported languages.

The complete contract inventory also includes channel preferences/search,
registration/profile, burn settings, reports, translations, upgrades,
moments, team sessions/history, event querying, and 55 wallet routes.
For example, event query uses `POST v2/ws/query`; team history uses
`sessions-api/v1/sessions/{session_id}/messages`.

API annotation mapping was verified against Retrofit parsing in
`o90/q.java:578-594`, not guessed from obfuscated names. Each JSON contract
records HTTP method, route, body/response types, parameter annotations,
component classification, and source/line evidence.
These schemas are references for our own specification, not proof of
server validation, default values, authorization, or response semantics.

## Independent implementation decision

The product goal is our own comparable messenger, not use of Mosavi services.
We will use public, documented protocols and our own infrastructure.

| Layer | Bootstrap | Independent destination |
| --- | --- | --- |
| UI and conversation rules | Our shell/core package | Our maintained UI/domain |
| Identity and transport | Isolated 0xchat adapter | Own identity/session storage and Nostr adapter |
| DMs | Upstream NIP-17 | Documented standard protocol; fail-closed verification |
| Groups | Existing upstream functionality | Explicit group protocol/trust model with rotation tests |
| Attachments | Existing upstream functionality | Own encrypted storage/resumable upload service |
| Calls | Existing upstream functionality | Own authorization, state/signaling, TURN/SFU integration |
| Push | Upstream integration | Own metadata-minimizing push policy/service |
| Migration | Upstream account/database | Versioned migration with unlock preservation |

The independent domain currently exposes only messaging contracts, identity
session checks, conversation-history rules, and text sending. The own inbox
and direct-chat UI depend on an injected gateway. The sole upstream messaging
adapter is replaceable; default upstream launch remains available.
An offline preview is deliberately in-memory and is not an encrypted client.

Native package IDs, branding, Firebase/service configuration, wallet,
calling, onboarding, and protected-account unlock remain upstream.
**Do not publish a mobile release or claim full feature parity yet.**
Preserve MIT/LGPL notices and review distribution obligations; an adapter
boundary does not remove upstream license obligations.

## Reproduction

Keep downloaded/decompiled artifacts in a private local directory, not Git.
Use JADX 1.5.7 and the dependencies in `tools/requirements-apk.txt`.

```sh
jadx --no-res -d "$ARTIFACTS/mosavi-jadx" "$ARTIFACTS/mosavi_1.9.4.apk"
jadx --no-src -d "$ARTIFACTS/mosavi-resources" "$ARTIFACTS/mosavi_1.9.4.apk"
python tools/apk_inspector.py "$ARTIFACTS/mosavi_1.9.4.apk" \
  --output research/mosavi-1.9.4.json
python tools/jadx_inventory.py --sources "$ARTIFACTS/mosavi-jadx/sources" \
  --resources "$ARTIFACTS/mosavi-resources/resources" \
  --jadx-log "$ARTIFACTS/jadx.log" --output-dir research
python tools/environment_inspector.py --apk "$ARTIFACTS/mosavi_1.9.4.apk" \
  --provider-source "$ARTIFACTS/mosavi-jadx/sources/fm/s.java" \
  --output research/mosavi-environment.json
python tools/native_inventory.py "$ARTIFACTS/mosavi_1.9.4.apk" \
  --output research/mosavi-native.json
jadx --no-res --single-class pm.c --decompilation-mode simple \
  --single-class-output "$ARTIFACTS/pm-c-simple.java" \
  "$ARTIFACTS/mosavi_1.9.4.apk"
python3 -m unittest discover -s tools/tests
```

Capture the initial JADX command's output in `jadx.log`; nonzero status can
occur because of partial method reconstruction. The environment inspector is
specific to the observed provider shape and fails on unsupported derivation.
It does not contact any recovered service.

## Remaining verification gates

Before claiming full reverse engineering or protocol compatibility:
run the APK on an authorized arm64 device/test environment; document
two-account sends/receives, offline/reconnect behavior, group membership
changes/key rotation, recall/expiry, encrypted media/ranges, call deadlines,
notification payloads, account switching, unlock, migration, and backup.
Capture only test-account traffic with consent and without bypassing service
authorization.

Native implementation analysis, unresolved critical decompilations, exact
active feature/config selection, backend enforcement, and interoperability
fixtures remain separate work. No emulator/adb setup or connected device was
available for the current analysis. A present KVM device alone does not
establish an arm64 execution environment.
