# RelayChat End-User Guide

> **Languages**: **English** | [简体中文](README.zh-CN.md)  
> **Related Docs**: [System Architecture & Design](../architecture/system-architecture.md) · [中文架构与设计文档](../architecture/system-architecture.zh-CN.md)

Welcome to **RelayChat** — a sovereign, decentralized, multi-plane encrypted communication client that works seamlessly across global **Nostr** relays, **IETF OpenMLS (RFC 9420)** group trees, and **zero-internet BLE / Wi-Fi Direct** offline mesh networks (including **BitChat** compatibility).

No phone number, email address, or central account server is ever required.

---

## Table of Contents

1. [Communication Planes at a Glance](#1-communication-planes-at-a-glance)
2. [Onboarding & Sovereign Identity Modes](#2-onboarding--sovereign-identity-modes)
3. [Unified Inbox, Encrypted Messaging, Attachments & Voice Notes](#3-unified-inbox-encrypted-messaging-attachments--voice-notes)
4. [End-to-End Encrypted Audio & Video Calls](#4-end-to-end-encrypted-audio--video-calls)
5. [Marmot OpenMLS Group Security Inspector](#5-marmot-openmls-group-security-inspector)
6. [Offline Nearby Mesh (`RelayMesh`) & `BitChat` Compatibility](#6-offline-nearby-mesh-relaymesh--bitchat-compatibility)
7. [Contacts, NIP-05 Verification & Key-Rotation Quarantine](#7-contacts-nip-05-verification--key-rotation-quarantine)
8. [Settings, Relays, Multi-Device Pairing & Encrypted Backups](#8-settings-relays-multi-device-pairing--encrypted-backups)
9. [Encrypted Local Vault Lock (PIN & Biometrics)](#9-encrypted-local-vault-lock-pin--biometrics)
10. [Mobile & Desktop Adaptive Experience](#10-mobile--desktop-adaptive-experience)
11. [Troubleshooting & Security FAQ](#11-troubleshooting--security-faq)

---

## 1. Communication Planes at a Glance

RelayChat unifies four cryptographic transport planes into a single inbox while enforcing strict security boundaries between encrypted and public channels:

| Plane | Use Case | Cryptographic Suite | Internet Needed? |
| :--- | :--- | :--- | :--- |
| **Nostr NIP-17 DM** | Metadata-private 1:1 direct messages | `NIP-44 v2` (XChaCha20-Poly1305) + `NIP-59` Gift-Wrap | Yes (Relays) |
| **Marmot OpenMLS Group** | Scalable group chat with forward secrecy & post-compromise healing | `OpenMLS` (`RFC 9420`, X25519 + ChaCha20-Poly1305) | Yes (Relays) |
| **Nostr NIP-28 Channel** | Open community discussion rooms | `BIP-340` Schnorr-signed public events (`kind 40–44`) | Yes (Relays) |
| **RelayMesh & BitChat** | Zero-internet nearby DMs, store-and-forward courier & public emergency broadcast | `Noise_XX_25519_ChaChaPoly_BLAKE2s` (DMs) / `BitChat v1` ≤255B frames | **No** (BLE / Wi-Fi Direct / LAN UDP) |

---

## 2. Onboarding & Sovereign Identity Modes

When you launch RelayChat for the first time (or click **Add Account** in the top bar / Settings), the **Onboarding Screen** lets you initialize or recover your cryptographic identity.

![RelayChat Sovereign Onboarding Screen](screenshots/01-onboarding-identity.png)

### Choosing an Onboarding Mode

Use the segmented mode selector at the top of the card to choose how to sign in:

1. **Create Identity (`创建身份`) — Recommended for new users**
   - Generates a fresh **secp256k1** Nostr keypair (`npub1...`) and an independent **Ed25519 / X25519** offline `RelayMesh` keypair locally inside your encrypted vault.
   - Enter an optional **Display Name** (e.g., `Alice Sovereign`), verify your default Nostr relay list (`wss://relay.damus.io`, `wss://nos.lol`, etc.), and click the green submit button.
2. **Import Key (`导入私钥`)**
   - Paste an existing `nsec1...` Bech32 secret key, raw 64-character hex secret key, or a password-encrypted **NIP-49 (`ncryptsec1...`)** key.
   - If importing `ncryptsec1...`, enter its decryption password in the NIP-49 password field.
3. **NIP-46 Remote Signer (`远程签名`)**
   - Enter a `bunker://<pubkey>?relay=wss://...&secret=...` URI.
   - Your private signing key stays inside your remote hardware/bunker signer; RelayChat negotiates encrypted NIP-46 RPC signing requests over Nostr relays.
4. **MLS Multi-Device Pairing (`扫码配对`)**
   - Paste or scan a `relaychat.device.pair.v1` token exported from your primary device to enroll this device as an authenticated OpenMLS leaf device.
5. **Restore Encrypted Backup (`恢复备份`)**
   - Paste a portable `RCHATBK1:...` backup bundle and enter your Argon2id passphrase to restore your identity, endpoints, and paired metadata.
6. **Pure Offline Local Mesh (`纯离线近场`)**
   - Creates an air-gapped `RelayMesh` identity for zero-internet field operations without touching any Nostr relay.

---

## 3. Unified Inbox, Encrypted Messaging, Attachments & Voice Notes

After onboarding, RelayChat opens the **Chats (`聊天`)** workspace. On desktop and tablet screens (`≥ 860 px`), the left pane displays your unified multi-plane inbox while the right pane renders the active encrypted timeline.

![Unified Multi-Plane Chats Split-Pane View](screenshots/02-chats-multi-plane.png)

### Inbox Navigation & Filtering

- **Global Local Search (`全局检索本地已解密消息`)**: Searches across decrypted plaintext stored exclusively in your local encrypted SQLite database — zero search queries ever leave your device.
- **Plane Filter Chips**: Filter conversations instantly by **All (`全部`)**, **Nostr**, **MLS Groups (`MLS群组`)**, **Nearby Mesh (`附近Mesh`)**, or **Archived (`归档`)**.
- **Start a New Conversation (`+ 新建`)**:
  1. Click **`+ 新建`** in the inbox header.
  2. Choose a conversation preset:
     - **Nostr NIP-17 Gift-Wrapped DM** (enter recipient `npub1...` or 64-char hex pubkey)
     - **Marmot OpenMLS Group** (enter a group title and comma-separated member pubkeys)
     - **Nostr NIP-28 Public Channel** (enter channel title or existing channel event ID)
     - **RelayMesh Noise XX Offline DM** (enter a verified 64-char mesh peer fingerprint)
  3. Click **Confirm** to open the conversation immediately.

### Rich Messaging Capabilities

- **Quoted Replies, Edits & Redactions**: Click the **`⋮`** menu on any message bubble to **Reply (`引用回复`)**, **Edit (`编辑消息`)**, **Redact/Delete (`撤回销毁`)**, **React (`👍 / ❤️ / 🔐 / 🚀`)**, or **Forward (`跨会话转发`)**.
- **Cross-Plane & Public Broadcast Guardrails**:
  - Forwarding a message from an encrypted room to another plane (or into a public NIP-28 / BitChat channel) opens a mandatory **Audience Confirmation Dialog** so confidential content is never accidentally leaked to a public broadcast plane.
- **Client-Side Encrypted Attachments (`📎`)**:
  - Clicking the paperclip icon encrypts your file locally with a random one-time **AES-256-GCM** key, verifies its ciphertext **SHA-256** digest, uploads only the opaque ciphertext blob to your configured **Blossom** server, and transmits the decryption key inside the encrypted chat message.
  - Clicking the trash icon (`🗑`) on an attachment sends a signed Blossom deletion request to purge the remote ciphertext blob.
- **Encrypted 16 kHz Voice Notes (`🎤`)**:
  - Click the microphone button in the composer to record a voice memo, encrypt it via AES-256-GCM, and send it with an interactive **waveform scrubber** and duration badge.
- **Disappearing Messages (Burn-After-Reading `⏱`)**:
  - Click the timer icon in the composer to set a per-message expiration TTL (`Off`, `5 min`, `1 hour`, `24 hours`, `7 days`). Expired messages are cryptographically purged from local storage.

### Delivery Status Indicators

| Status | Meaning |
| :--- | :--- |
| `queued` | Saved in your encrypted local outbox while offline; will auto-flush when a relay or mesh peer becomes reachable. |
| `sending` | Currently publishing to configured relays or nearby GATT/UDP radio peers. |
| `accepted` | Confirmed (`OK`) by at least one Nostr relay or accepted by the local mesh transport. |
| `delivered` | Cryptographically acknowledged by the recipient device. |
| `read` | Opened and marked read by the recipient. |
| `failed` | Relay/transport rejected delivery — click **Retry** directly on the message bubble. |

---

## 4. End-to-End Encrypted Audio & Video Calls

Every 1:1 NIP-17 DM, Marmot OpenMLS group, and Noise XX Mesh DM supports end-to-end encrypted real-time voice and video calls.

![Active E2EE Video Call Overlay and Controls](screenshots/03-e2ee-video-call.png)

### Starting, Verifying & Managing a Call

1. **Start Audio or Video Call**: Click the **Phone (`📞`)** or **Video Camera (`📹`)** icon in the conversation header.
2. **Verify Call E2EE Fingerprint**:
   - The active call banner displays **`E2EE 通话中 (connected)`**, the current **`Epoch #`**, and the **Safety Key Fingerprint** (e.g., `9f86d081884c...`).
   - Media frames are encrypted end-to-end on your device using **AES-256-GCM SFrame** ratcheted frame keys before reaching any WebRTC / LiveKit SFU relay. Even the SFU server cannot decode your voice or video.
   - Read the short hex fingerprint aloud to your peer on your first call to confirm zero man-in-the-middle tampering.
3. **Live Call Controls**:
   - **Mute / Unmute (`静音 / 取消静音`)** & **Camera On / Off (`开启视频 / 关闭视频`)**.
   - **Rotate Media Keys (`轮换密钥`)**: Ratchets the live call `Key Epoch` forward immediately. Only the authorized call owner/initiator or membership transition can trigger a `rekey` epoch bump.
   - **Manage Participants (`成员轮换`)**: Add or remove participants mid-call; removing a participant automatically ratchets the media key epoch so removed members cannot decrypt subsequent frames.
   - **Copy Invitation Capability (`复制邀请凭据`)**: Copies a scoped capability token to invite an authorized participant.
   - **Hang Up (`挂断结束`)**: Cleanly terminates the media session and wipes ephemeral frame keys from memory.

---

## 5. Marmot OpenMLS Group Security Inspector

In any **Marmot OpenMLS** group conversation, click the **Group Security (`👤⚙`)** icon in the header to open the **OpenMLS Group Security Inspector**.

![Marmot OpenMLS Group Security Inspector Modal](screenshots/04-openmls-group-security.png)

### What You Can Do Here

- **Inspect Epoch & Hidden Routing ID**:
  - View the current **MLS Epoch** (e.g., `Epoch #2`). Every member addition, removal, or leaf key update increments the epoch and derives completely new tree secrets.
  - RelayChat publishes group ciphertexts under a **routing identifier** that hides your true internal OpenMLS `GroupID` from untrusted Nostr relays.
- **Publish Fresh `KeyPackage` (`发布最新 KeyPackage`)**: Uploads fresh one-time OpenMLS `KeyPackage`s so contacts can invite you to encrypted groups asynchronously while you are offline.
- **Self-Update Leaf Key (`自更新叶节点密钥`)**: Performs an RFC 9420 `SelfUpdate` commit, immediately healing group confidentiality (**Post-Compromise Security / PCS**) if temporary state was ever exposed.
- **Add / Remove Members & Leave Group**: Invite members by `npub` / 64-hex pubkey, remove compromised members (advancing the epoch), or click **Leave Group (`退出群组`)**.

---

## 6. Offline Nearby Mesh (`RelayMesh`) & `BitChat` Compatibility

Switch to the **Nearby (`附近`)** tab to communicate **with zero internet, cellular service, or Wi-Fi router** using Bluetooth Low Energy (BLE GATT), Wi-Fi Direct / MultipeerConnectivity, and local UDP multicast.

![Nearby Offline BLE Mesh Radar, Signed QR Proof and BitChat Compatibility](screenshots/05-nearby-mesh-bitchat.png)

### Step-by-Step Offline Mesh Workflow

1. **Choose a Radio Duty-Cycle Mode**:
   - **Off (`关闭`)**: Disables BLE advertising/scanning and local UDP sockets.
   - **Power Saver (`省电低占空比`)**: Low-frequency background beacon scanning for multi-day battery life.
   - **Balanced (`均衡`)**: Recommended everyday background discovery mode.
   - **Foreground High-Frequency (`前台高频`)**: Minimum latency discovery and rapid chunk transfer when actively chatting nearby.
2. **Enable Store-and-Forward Courier (`启用离线信使存储转发`)**:
   - When enabled, your device temporarily caches up to **256 encrypted Noise XX frames (max 8 MiB)** for unreachable peers and automatically delivers them when encountering the recipient later ("data-mule / sneaker-net" routing) without ever being able to read the plaintext.
3. **Face-to-Face QR Identity Verification (`生成我的签名二维码载荷`)**:
   - Click **Generate My Signed QR Payload (`生成我的签名二维码载荷`)** to render an **ISO/IEC 18004 QR Code** containing your `relaychat.mesh.id.v1` Ed25519 proof (and optional Schnorr dual-signature binding your online Nostr `npub` to your offline Mesh fingerprint).
   - Have your contact scan your QR code (or paste the signed JSON payload and click **Verify & Pin Key (`校验并固定密钥`)**). Once pinned, RelayChat permanently protects that contact against BLE impersonation.
4. **Open Public Mesh & `BitChat` Channels**:
   - **`#nearby-general` (`打开 #nearby-general 近场广播`)**: Multi-hop nearby public room over `RelayMesh v1`.
   - **`BitChat Public Mesh` (`打开 BitChat v1 二进制兼容频道`)**: Wire-compatible with **BitChat v1** (`≤ 255-byte` BLE packets with automatic LZ4 compression and a live **138-byte / 460-byte UTF-8 composer counter**).

---

## 7. Contacts, NIP-05 Verification & Key-Rotation Quarantine

Open the **Contacts (`联系人`)** tab to manage peers across Nostr and `RelayMesh`, verify human-readable domain identities, and respond to cryptographic key-change alerts.

![Contacts List, NIP-05 Verification and Key-Rotation Quarantine](screenshots/06-contacts-trust-quarantine.png)

### Managing Cryptographic Trust

- **Filter & Sync**: Switch between **All (`全部`)**, **Nostr**, **Mesh**, and **Blocked (`已屏蔽`)**, or click **Sync NIP-02 (`同步 NIP-02`)** / **Publish NIP-02 (`发布 NIP-02`)** to synchronize your Nostr follow list.
- **NIP-05 Domain Verification**: Enter an address such as `alice@relaychat.io` and click **Verify NIP-05 (`核验 NIP-05`)**. RelayChat queries `https://<domain>/.well-known/nostr.json` over TLS, validates the hex public key mapping, and lets you add the verified contact in one click.
- **Trust States & Automatic Key-Rotation Quarantine**:
  - `已核验` (**Verified**): Cryptographically pinned via face-to-face QR scan or verified identity binding.
  - `未核验` (**Unverified**): Known public key / TOFU (Trust-On-First-Use), not yet verified out-of-band.
  - `隔离待核验` (**Quarantined — Key Rotated!**): **Automatic MITM Defense.** If a previously pinned nearby node or peer advertises a *different* static key, RelayChat immediately places the peer into **Quarantine**, displays a prominent red warning card on the Nearby tab, and **blocks all outbound encrypted DMs** to that peer until you either re-verify their new QR code in person or explicitly block them.
  - `已屏蔽` (**Blocked**): Drops all inbound events/frames from this peer and prevents outbound sends.

---

## 8. Settings, Relays, Multi-Device Pairing & Encrypted Backups

Open the **Settings (`设置`)** tab to configure network endpoints, privacy protections, multi-device OpenMLS leaf nodes, and sovereign encrypted backups.

![Settings View — Profile, Paired Devices and Encrypted Backup](screenshots/07-settings-relays-devices-backup.png)

### Key Configuration Sections

1. **Multi-Account Switcher**: Switch instantly between multiple Nostr / NIP-46 / Offline Mesh accounts or add a new isolated vault session.
2. **Relay & Service Endpoints (`中继与辅助服务端点`)**:
   - Configure general Nostr relays, dedicated **NIP-17 DM inbox relays**, **Blossom** encrypted media server URL, optional **`relaychatd` auxiliary push/sync service**, and **LiveKit / WebRTC SFU** call URL.
   - Publish your **NIP-65 (`kind 10002`)** read/write relay table so peers know which inbox relays accept your gift-wrapped DMs.
3. **Screen Privacy & Auto-Lock (`防截屏与后台应用切换器模糊保护`)**:
   - Enables Android `WindowManager.LayoutParams.FLAG_SECURE` screenshot blocking, iOS App-Switcher Gaussian privacy blur, and automatic database vault locking when backgrounded.
4. **NIP-00 Public Profile (`kind 0`)**: Update and sign your `display_name`, `nip05` handle, and bio across connected relays.
5. **Marmot Multi-Device OpenMLS Pairing & Push Awakening**:
   - Click **Generate Device Pairing Code (`生成新设备扫码配对码`)** to display an ephemeral QR code for linking your phone or laptop as a separate OpenMLS leaf device.
   - Click **Refresh Device List (`刷新设备列表`)** to inspect active devices and **Revoke** any lost device in a single click.
6. **Encrypted Vault Backup & Session Destruction (`U15`)**:
   - Enter a strong passphrase and click **Generate Encrypted Backup (`生成加密备份`)** to export:
     - **Portable Full-Vault Bundle (`RCHATBK1:...`)**: Protected with **Argon2id** key derivation + **XChaCha20-Poly1305** AEAD.
     - **Standard NIP-49 Key (`ncryptsec1...`)**: Compatible across third-party Nostr clients.
   - **Sweep Expired Messages (`清理已到期阅后即焚消息`)**: Immediately purges expired disappearing messages and local attachment caches.
   - **Logout vs Wipe Local Data**: **Logout** closes the active session generation; **Wipe Local Data (`彻底销毁本地数据`)** cryptographically erases the account's keys, conversations, and local vault records.

---

## 9. Encrypted Local Vault Lock (PIN & Biometrics)

RelayChat protects your local SQLite database master key with **Argon2id** PIN derivation and OS hardware keystores (**Android Keystore `BiometricPrompt`**, **iOS Keychain `LocalAuthentication`**, **Linux `libsecret`**).

![Encrypted SQLite Vault PIN and Biometric Lock Screen](screenshots/08-vault-pin-lock.png)

- **Setting & Locking Your Vault**: In **Settings**, enter a PIN in the **App Lock PIN** card, click **Enable PIN (`启用 PIN`)**, and click **Lock Now (`立即锁定`)** (or let RelayChat auto-lock when minimized).
- **Unlocking**: Enter your PIN and click **Unlock Vault (`解锁加密库`)**, or tap the **Fingerprint / Biometric button** next to it for hardware-backed biometric unlock.
- **Brute-Force Cooldown Defense**: Repeated incorrect PIN attempts trigger an exponential cooldown timer (`pin-cooldown-banner`) and increment the engine's session generation so background isolates cannot access locked keys.

---

## 10. Mobile & Desktop Adaptive Experience

RelayChat shares 100% of its Rust cryptographic engine and Flutter Material 3 UI across **Android, iOS, Linux, macOS, and Windows**, adapting smoothly to every screen size:

<p align="center">
  <img src="screenshots/09-mobile-portrait-chat.png" width="380" alt="RelayChat Mobile Portrait Responsive Layout" />
</p>

- **Mobile Portrait (`< 760 px`)**: Automatically switches to a single-pane navigation flow with a back button in the conversation header, touch-optimized voice/attachment composer controls, and a 4-tab Material 3 **Bottom Navigation Bar (`聊天 / 附近 / 联系人 / 设置`)**.
- **Tablet & Desktop (`≥ 860 px`)**: Expands into a side **NavigationRail** plus a persistent two-column inbox + conversation split view.

---

## 11. Troubleshooting & Security FAQ

### Q1: Why is my message stuck in `queued`?
- Your device is currently offline or none of your configured Nostr relays acknowledged the event yet. RelayChat stores `queued` ciphertexts safely in your local encrypted outbox and flushes them automatically on reconnect — or you can click the **Flush Outbox (`立即重发队列`)** icon in the inbox header.

### Q2: Why can't I send a message to a contact marked `隔离待核验` (Quarantined)?
- That contact's static cryptographic key changed since you last verified them. To protect you from a Man-in-the-Middle (MITM) attack, RelayChat hard-blocks outbound encrypted messages to quarantined peers. Meet or verify your contact out-of-band, scan their new signed QR code (or select **Re-Trust** in Contacts / Nearby once confirmed), and sending will resume immediately.

### Q3: Why does `BitChat Public Mesh` cap messages at 138–460 UTF-8 bytes?
- BitChat operates over raw **≤ 255-byte BLE GATT frames** so emergency messages can hop across low-power Bluetooth radios without IP fragmentation. RelayChat automatically applies **LZ4** compression for payloads that compress cleanly into a single BLE frame and displays a live byte counter in the composer. For longer messages up to 4 KiB offline, start a **RelayMesh Noise XX DM** or `#nearby-general` room, which uses authenticated chunking and reassembly.

### Q4: If I lose my device and forgot my passphrase, can RelayChat servers recover my account?
- **No.** RelayChat is zero-knowledge and self-sovereign: no server ever holds your `nsec`, OpenMLS leaf private keys, or SQLite master key. Always export an **`RCHATBK1` / `ncryptsec1`** backup in **Settings** and store your passphrase safely offline.
