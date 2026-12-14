# RelayChat (微联) End-User Guide — WeChat-Style Consumer Edition

> **Documentation Hub**: [All Docs](../README.md) · **Languages**: **English** | [简体中文](README.zh-CN.md)  
> **Related Docs**: [System Architecture & Design](../architecture/system-architecture.md) · [中文架构与设计文档](../architecture/system-architecture.zh-CN.md) · [Security Summary](../security/audit-summary.md)

Welcome to **RelayChat (微联)** — a private messenger designed to feel **as effortless and familiar as WeChat**, requiring **zero phone number or email**, and working seamlessly both online and completely offline via nearby Bluetooth.

RelayChat adopts the familiar **4-tab WeChat layout (`消息 Chats · 通讯录 Contacts · 发现 Discover · 我 Me`)**, automatically hiding complex cryptographic protocols and server settings behind the scenes so anyone can start chatting in seconds.

---

## Table of Contents

1. [One-Step Welcome: Enter Your Nickname & Start](#1-one-step-welcome-enter-your-nickname--start)
2. [Chats (`消息`): Instant Optimistic Messaging, Markdown, Voice, Files & Saved Messages](#2-chats-消息-instant-optimistic-messaging-markdown-voice-files--saved-messages)
3. [Private Audio & Video Calls](#3-private-audio--video-calls)
4. [Group Chat Info (`群聊信息`): Announcements, Member Grid & Quick Invites](#4-group-chat-info-群聊信息-announcements-member-grid--quick-invites)
5. [Discover (`发现`): Offline Nearby Mesh, Walkie-Talkie PTT, SOS Broadcast & QR Card](#5-discover-发现-offline-nearby-mesh-walkie-talkie-ptt-sos-broadcast--qr-card)
6. [Contacts (`通讯录`): A–Z Directory, 60-Digit Safety Number & Device-Change Alerts](#6-contacts-通讯录-az-directory-60-digit-safety-number--device-change-alerts)
7. [Me (`我`): Dark Mode, Language, Duress PIN, Tor Proxy, Devices & Backup](#7-me-我-dark-mode-language-duress-pin-tor-proxy-devices--backup)
8. [Screen Lock PIN & Biometric Unlock](#8-screen-lock-pin--biometric-unlock)
9. [Desktop & Mobile Adaptive WeChat Experience](#9-desktop--mobile-adaptive-wechat-experience)
10. [Dark Mode, Offline Location Cards & Trust-Gated Approval Cards](#10-dark-mode-offline-location-cards--trust-gated-approval-cards)
11. [Frequently Asked Questions (FAQ)](#11-frequently-asked-questions-faq)

---

## 1. One-Step Welcome: Enter Your Nickname & Start

Launching RelayChat for the first time requires no phone number, no SMS code, and zero server configuration:

![One-Step WeChat-Style Welcome Card](screenshots/01-onboarding-identity.png)

1. **Instant Start (Recommended)**: Simply enter your **Nickname** (e.g., `林晓薇`) and tap the green **Start (`开始使用`)** button. Your private identity and default connection are configured automatically.
2. **Existing Account / Offline Mode**: Tap **`已有账号 / 扫码登录 / 恢复备份`** below the card to:
   - Scan a login QR code from another phone or computer;
   - Paste an encrypted backup bundle and passphrase to restore your account;
   - Create a pure offline nearby account when completely off-grid.
3. **Custom Server (Optional)**: Advanced self-hosters can tap `自定义服务器`; everyday users never need to touch it.

---

## 2. Chats (`消息`): Instant Optimistic Messaging, Markdown, Voice, Files & Saved Messages

The **Chats (`消息`)** workspace adopts authentic shadow-free WeChat 4.0 visual cues paired with bundled **`Inter` + `JetBrains Mono`** (~1.5 MB) and OS-native Chinese typography (`PingFang SC` / `HarmonyOS Sans` / `Microsoft YaHei UI` / `Noto Sans CJK`): a flat `#2E2E2E` left icon sidebar on desktop, compact full-width conversation rows with classic square-rounded avatars, and a crisp `#EDEDED` chat canvas with solid white incoming bubbles, `#95EC69` outgoing bubbles, and flat neutral reply quote chips.

![PC WeChat Split-Screen Chat Workspace](screenshots/02-chats-multi-plane.png)

### Finding & Starting Chats

- **Local Instant Search & In-Chat Search (`搜索聊天记录或联系人`)**: Search globally across all decrypted history (`Ctrl/Cmd+F`) or filter inside a single conversation via the `···` header menu — zero search terms ever leave your device.
- **Quick Filters, Message Requests & Folded Chats**: Filter by **All (`全部`)**, **Friends (`好友`)**, **Groups (`群聊`)**, **Nearby (`附近`)**, **Message Requests (`陌生人请求`)**, or **Folded Chats (`折叠`)**.
- **Saved Messages (`文件传输助手`)**: Keep encrypted personal notes, links, and files synced to yourself (accessible from **Contacts → 文件传输助手**).
- **New Chat (`+`)**: Tap `+` in the top-right of the chat list to message a friend, start a **Group Chat (`发起群聊`)**, join a **Public Channel (`公共频道`)**, or start a **Nearby Face-to-Face Chat (`附近面对面私聊`)**.

### Everyday Messaging Features

- **Instant Non-Blocking Optimistic Sending**: Messages appear immediately as you type without locking the composer — you can fire off multiple consecutive messages, switch chats, or browse settings while uploads or syncs run in parallel. If a message fails during a network drop, a red retry icon appears beside that bubble for one-tap resend.
- **Rich Markdown, Inline Code & Pinned Messages**: Supports `**bold**`, `*italic*`, `` `inline code` `` (rendered in crisp `JetBrains Mono`), safe link confirmation, **Pinned Message banners (`置顶消息`)**, `@mention` autocomplete, and **Multi-Select** batch forward/recall.
- **Composite 4/9-Grid Group Avatars & Beaked Bubbles**: Group chats automatically synthesize WeChat's signature 4/9-grid mosaic avatar, paired with side-beaked white/`#95EC69` speech bubbles and centered 5-minute interval timestamps.
- **Emoji Picker (`😊`) & Expandable `+` Action Tray**: Tap `😊` for quick emoji input, or tap `+` to expand the bottom action grid (**Album/Files · Voice Note · Offline Location · Audio Call · Video Call · Auto-Delete Timer · Group Info**).
- **Proportional Voice Bars (`🎤`) & Hold-to-Talk**: Long-press the microphone to record (slide up to cancel), tap anywhere on a waveform to seek, and cycle playback speed (`1x → 1.5x → 2x`) directly on the bubble.
- **Standalone File Cards & Media Gallery**: PDFs, images, spreadsheets, and archives render as clean file cards with color-coded badges and one-tap **Download (`下载`)**; open **Media & Files (`聊天媒体与文件`)** from the `···` menu to browse all shared photos and files in a grid.
- **Quote, React, Pin & Recall (`···`)**: Tap `···` beside any bubble to **Quote (`引用`)**, **React (`👍` / `🔥`)**, **Pin (`置顶`)**, **Edit**, **Forward**, or **Recall** a message.

---

## 3. Private Audio & Video Calls

Click the **Voice Call (`📞`)** or **Video Call (`📹`)** icon in any direct or group chat header to start an end-to-end encrypted call.

![Active Video Call Banner in WeChat Chat Room](screenshots/03-e2ee-video-call.png)

- **Live Call Strip**: Toggle **Mute (`静音`)**, **Camera (`摄像头`)**, inspect or invite **Call Members (`通话成员`)**, or tap **Hang Up (`挂断`)**.
- **Incoming Call Banner**: Incoming calls appear at the top of the app with one-tap **Answer (`接听`)** and **Decline (`挂断`)** actions.

---

## 4. Group Chat Info (`群聊信息`): Announcements, Member Grid & Quick Invites

Tap the **Group Info** icon in the top-right of any group chat to open the persistent desktop right-hand **Group Chat Info (`群聊信息`)** drawer (or modal sheet on mobile):

![WeChat-Style Group Chat Info Drawer and Announcement Banner](screenshots/04-openmls-group-security.png)

- **Group Announcements (`群公告`) & Group Rename**: Publish pinned group announcements displayed directly beneath the chat header and rename groups anytime.
- **Avatar Member Grid**: View every member's rounded-square avatar and nickname, tap **`+`** to invite friends, or remove members with automatic forward-secret key rotation.
- **Leave Group (`退出群聊`)**: Cleanly exit the group at any time.
- **Collapsed Security Details**: Forward-secret OpenMLS group encryption runs automatically in the background; manual key rotation (`Self-Update`) stays neatly tucked inside `安全详情`.

---

## 5. Discover (`发现`): Offline Nearby Mesh, Walkie-Talkie PTT, SOS Broadcast & QR Card

Switch to **Discover (`发现`)** to chat with people around you **even on an airplane, on a mountain trail, or during a network outage** using Bluetooth and local Wi-Fi:

![Discover Tab: One-Switch Offline Nearby Chat, Walkie-Talkie, SOS and My QR Card](screenshots/05-nearby-mesh-bitchat.png)

1. **One-Switch Nearby Chat (`附近无网畅聊`)**: Flip the green switch on — your device automatically discovers nearby friends over BLE GATT and LAN UDP/mDNS with zero technical setup.
2. **Nearby Public Lounge (`附近大家聊`)**: Jump into the local offline group room with people around you.
3. **Walkie-Talkie Auto-Play (`对讲机自动外放`)**: Toggle hands-free speaker auto-play for incoming voice notes — ideal for hiking teams, event crews, or field inspections.
4. **SOS Emergency Broadcast (`发送 SOS 紧急求救广播`)**: Broadcast a signed multi-hop emergency distress message with optional GPS coordinates and accuracy to everyone in offline radio range.
5. **My Face-to-Face QR Card & Scanner**:
   - Tap **My Face-to-Face QR Code (`我的面对面二维码`)** to display your ISO/IEC 18004 QR business card (linking your offline and online identities);
   - Friends nearby can tap **Scan Nearby Friend (`扫一扫加身边好友`)** to verify and connect in person.
6. **More Offline Options (Collapsed)**: Power modes, store-and-forward courier relay, and BitChat compatibility remain available inside `更多无网连接选项` when needed.

---

## 6. Contacts (`通讯录`): A–Z Directory, 60-Digit Safety Number & Device-Change Alerts

Open **Contacts (`通讯录`)** to manage friends, verify identities, and start conversations in one tap:

![WeChat-Style Contacts List, 60-Digit Safety Number and Device-Change Safety Prompt](screenshots/06-contacts-trust-quarantine.png)

- **A–Z Directory, Quick-Index Gutter & Personal Business Card**: Friends are grouped alphabetically (`A–Z #`) with a right-hand quick-jump index bar; on desktop, selecting any contact displays their **Personal Business Card** with one-click **Message (`发消息`)** and **Voice Call (`语音通话`)** actions.
- **60-Digit Voice Safety Number (`语音核验安全码`)**: Displayed in monospaced `JetBrains Mono` digits on each verified contact's card so you can compare codes aloud over a call or in person.
- **Saved Messages, New Friends & Handle Lookup**: Jump to **Saved Messages (`文件传输助手`)**, add friends by short `wx_...` ID, face-to-face QR scan, or human-readable `name@domain.com` NIP-05 addresses, and sync/backup your contact list.
- **Device-Change Safety Reminder**: If a previously verified friend switches to an unrecognized device key, RelayChat displays a clear yellow safety card at the top and pauses messages to them until you tap **Confirm It's Them (`确认是本人`)**.

---

## 7. Me (`我`): Dark Mode, Language, Duress PIN, Tor Proxy, Devices & Backup

Open **Me (`我`)** to view your profile card and manage appearance, security, devices, and backups:

![WeChat-Style Me Tab Profile Card, Theme/Language Switcher and Settings](screenshots/07-settings-relays-devices-backup.png)

- **Profile Header & Status Pill**: Shows your avatar, nickname, friendly `wx_...` ID, and an interactive status pill (`🟢 在线`, `💻 工作中`, `☕ 休息一下`, `🏕 户外无网`).
- **Appearance, Visual Style & Language (`外观主题` / `主题风格` / `语言`)**: Switch live between **Light / Dark / System** modes AND **3 switchable signature themes** — **Pine Teal (`松墨`)**, **Signal Cobalt (`钴蓝`)**, and **Warm Paper (`宣纸`)** (6 curated flat combinations total, persisted locally per account), plus instant **简体中文 / English** toggling.
- **Account & Lock Security (`账号与锁屏安全`)**: Set a screen-lock PIN, optional **Duress PIN (`应急密码`)** for emergency vault lock/wipe, **DM Policy (`陌生人私信策略`)**, anti-spam Proof-of-Work, and screenshot/app-switcher privacy protection.
- **Logged-in Devices (`登录设备管理`)**: Generate a QR code to sign in on your tablet or desktop, or sign out old devices remotely.
- **Chat & Account Backup (`聊天与账号备份`)**: Export a password-protected backup bundle before switching phones.
- **Network & Server Settings (`网络与服务器`, Advanced)**: Configure custom relays, **1-scan Server Provisioning QR**, **Tor / SOCKS5 Proxy + Self-Test**, image compression quality, UnifiedPush wakeups, and one-tap **Connection Diagnostics**.

---

## 8. Screen Lock PIN & Biometric Unlock

Once a screen-lock PIN is enabled under **Me → Account & Lock Security**, locking the app (or minimizing it to the background) presents a clean WeChat-style lock card:

![Minimalist WeChat-Style Screen Lock and Biometric Unlock](screenshots/08-vault-pin-lock.png)

- Enter your PIN and tap **Unlock (`解锁`)**, or tap the **Fingerprint / Face icon** for instant hardware biometric unlock.

---

## 9. Desktop & Mobile Adaptive WeChat Experience

RelayChat runs natively across **Android, iOS, Linux, macOS, and Windows**, adapting automatically to both mobile portrait and desktop split-screen layouts:

<p align="center">
  <img src="screenshots/09-mobile-portrait-chat.png" width="380" alt="Mobile Portrait Immersive WeChat Chat Room" />
</p>

- **Mobile Portrait (`< 760 px`)**: Displays the 4-tab bottom bar (`消息 · 通讯录 · 发现 · 我`) on main lists and enters a **full-screen immersive chat room** (hiding the bottom bar with a top-left `<` back button) just like mobile WeChat.
- **Desktop & Tablet (`≥ 860 px`)**: Displays the classic PC WeChat three-column layout (`#2E2E2E` dark left sidebar + conversation list + chat room).

---

## 10. Signature Themes (Pine Teal · Signal Cobalt · Warm Paper), Dark Mode & Rich Cards

RelayChat combines WeChat's effortless ergonomics with its own **shadow-free, distinctive visual identity** — asymmetric `12/12/3/12 px` speech bubbles, theme-adaptive desktop navigation rail, Signal Amber (`#D97706`) offline-mesh indicators, and **3 switchable signature color palettes** (each supporting both Light and Dark modes) under **Me → Visual Style (`我 → 主题风格`)**:

- **Pine Teal (`静谧松墨`, Default)**: Shown throughout Sections 1–9 above and in Dark Mode below.
- **Signal Cobalt (`曜石信号`)**: Modern international cobalt-blue outgoing bubbles and crisp neutral surfaces.

![Signal Cobalt Signature Theme](screenshots/11-theme-signal-cobalt.png)

- **Warm Paper & Olive (`宣纸暖墨`)**: Warm editorial parchment canvas paired with deep olive accents for low-fatigue long reading.

![Warm Paper and Olive Signature Theme](screenshots/12-theme-warm-paper.png)

### Native Dark Mode, Offline Location Cards & Trust-Gated Approval Cards

Every signature palette includes a matching **Native Dark Mode** calibrated for high legibility across chat bubbles, file cards, code spans, and structured field/operations cards:

![Native Dark Mode with Pinned Message, Rich Markdown, Voice Note, Offline Location Card and Approval Action Card](screenshots/10-dark-mode-rich-features.png)

- **Offline Location Cards (`离线位置卡片`)**: Share GPS latitude, longitude, elevation, and a readable rendezvous label without contacting any external map API — works identically over internet relays and zero-internet BLE Mesh.
- **Trust-Gated Approval Action Cards (`审批动作卡片`)**: Teams and automated bots (such as `relaychat_bot`) can send structured Approve/Reject cards directly in encrypted chats. To prevent phishing, interactive action buttons are **automatically enabled only for verified/pinned contacts (or yourself)** and locked for unknown senders.

---

### Field use, delivery and storage

- In **New Chat**, choose **户外临时小队** to create an encrypted group with a 24-hour admission QR. The organizer approves requests. Expiry archives the organizer's local chat; it does not delete everyone's history. Use **+ → Poll → Check-in** for a timed roll call. Position and battery are separate, one-time opt-ins. A recipient can copy a status before it expires.
- **Safety check-in** is available in a verified private chat. Cancelling before the deadline prevents the scheduled message. The app must be running and unlocked to send; alerts more than 15 minutes late are skipped. A queued message is not delivery. Never rely on this as an emergency service.
- In **Discover → Offline map**, open a local WGS84 GeoJSON `FeatureCollection` with `license` and `attribution` (8 MiB maximum), then optionally overlay GPX (4 MiB maximum). GPS readings can be cached. Bearings are straight lines, not routes.
- Android Wi-Fi discovery does not guarantee a connection. Linux supports transparent serial modems at 115200 8N1: choose opposite A/B roles, share a unique random 32-byte Base64 key out of band, and rotate it if replay state is lost. The encrypted limit is 105 UTF-8 bytes. Manual Base64 frames are **not encrypted**.
- Stop an upload and select the unchanged file again to resume on a compatible server. **Media & Files** removes downloaded cache copies, not remote files. A removed copy may be irrecoverable if the server has expired it. History exports are plaintext.
- Search local history by filename, transcript, `from:` sender ID prefix or `on:YYYY-MM-DD` (UTC). Results are limited to 100. See [paired device sync](../security/personal-sync.md) for device trust, opt-in and revocation.

## 11. Frequently Asked Questions (FAQ)

### Q1: What if a message shows "Pending" or "Retry"?
- Your phone is temporarily offline. Messages are safely queued on your device and sent automatically as soon as internet or nearby Bluetooth connectivity returns, or you can tap **Retry (`重试`)** on the bubble.

### Q2: Why does RelayChat ask me to confirm a friend before sending?
- That friend's device key changed since you last verified them in person. To prevent impersonation, confirm with your friend and tap **Confirm It's Them (`确认是本人`)** on the yellow banner in **Contacts** or **Discover**.

### Q3: Can customer support recover my account if I lose my phone without a backup?
- **No.** RelayChat collects no phone numbers and stores zero account keys on central servers. Please create an encrypted backup under **Me → Chat & Account Backup** and keep your backup password safe.

> **For Developers & Security Auditors**: While the WeChat-inspired UI hides all protocol complexity from everyday users, every message and call is still powered underneath by **Nostr NIP-17/44/59 Gift-Wrap**, **IETF OpenMLS (RFC 9420)**, **Noise XX / BitChat v1 BLE Mesh**, and **AES-256-GCM SFrame media encryption**. See [System Architecture & Design](../architecture/system-architecture.md) for full cryptographic specifications.
