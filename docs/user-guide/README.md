# RelayChat (微联) End-User Guide — WeChat-Style Consumer Edition

> **Documentation Hub**: [All Docs](../README.md) · **Languages**: **English** | [简体中文](README.zh-CN.md)  
> **Related Docs**: [System Architecture & Design](../architecture/system-architecture.md) · [中文架构与设计文档](../architecture/system-architecture.zh-CN.md) · [Security Summary](../security/audit-summary.md)

Welcome to **RelayChat (微联)** — a private messenger designed to feel **as effortless and familiar as WeChat**, requiring **zero phone number or email**, and working seamlessly both online and completely offline via nearby Bluetooth.

RelayChat adopts the familiar **4-tab WeChat layout (`消息 Chats · 通讯录 Contacts · 发现 Discover · 我 Me`)**, automatically hiding complex cryptographic protocols and server settings behind the scenes so anyone can start chatting in seconds.

---

## Table of Contents

1. [One-Step Welcome: Enter Your Nickname & Start](#1-one-step-welcome-enter-your-nickname--start)
2. [Chats (`消息`): WeChat Speech Bubbles, Voice Notes, Files & Groups](#2-chats-消息-wechat-speech-bubbles-voice-notes-files--groups)
3. [Private Audio & Video Calls](#3-private-audio--video-calls)
4. [Group Chat Info (`群聊信息`): Member Grid & Quick Invites](#4-group-chat-info-群聊信息-member-grid--quick-invites)
5. [Discover (`发现`): One-Switch Offline Nearby Chat & Face-to-Face QR Card](#5-discover-发现-one-switch-offline-nearby-chat--face-to-face-qr-card)
6. [Contacts (`通讯录`): Add Friends, Handle Lookup & Device-Change Alerts](#6-contacts-通讯录-add-friends-handle-lookup--device-change-alerts)
7. [Me (`我`): Personal Card, Multi-Device QR Sync & Account Backup](#7-me-我-personal-card-multi-device-qr-sync--account-backup)
8. [Screen Lock PIN & Biometric Unlock](#8-screen-lock-pin--biometric-unlock)
9. [Desktop & Mobile Adaptive WeChat Experience](#9-desktop--mobile-adaptive-wechat-experience)
10. [Frequently Asked Questions (FAQ)](#10-frequently-asked-questions-faq)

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

## 2. Chats (`消息`): WeChat Speech Bubbles, Voice Notes, Files & Groups

The **Chats (`消息`)** workspace uses authentic WeChat visual cues: a dark-charcoal left icon sidebar on desktop, a clean conversation list with rounded-square avatars and red unread badges, and a soft `#EDEDED` chat room with white incoming bubbles and `#95EC69` WeChat-green outgoing bubbles.

![PC WeChat Split-Screen Chat Workspace](screenshots/02-chats-multi-plane.png)

### Finding & Starting Chats

- **Local Instant Search (`搜索聊天记录或联系人`)**: Searches your chat history locally on your device — zero search terms are ever sent to any server.
- **Quick Filters & Folded Chats**: Filter by **All (`全部`)**, **Friends (`好友`)**, **Groups (`群聊`)**, **Nearby (`附近`)**, or view **Folded Chats (`折叠的聊天`)**.
- **New Chat (`+`)**: Tap `+` in the top-right of the chat list to message a friend, start a **Group Chat (`发起群聊`)**, join a **Public Channel (`公共频道`)**, or start a **Nearby Face-to-Face Chat (`附近面对面私聊`)**.

### Everyday Messaging Features

- **Composite 4/9-Grid Group Avatars & Beaked Bubbles**: Group chats automatically synthesize WeChat's signature 4/9-grid mosaic avatar, paired with side-beaked white/`#95EC69` speech bubbles and centered 5-minute interval timestamps.
- **Emoji Picker (`😊`) & Expandable `+` Action Tray**: Tap `😊` for quick emoji input, or tap `+` to expand the classic bottom action grid (**Album/Files · Voice Note · Audio Call · Video Call · Auto-Delete Timer · Group Info**).
- **Proportional Voice Bars (`🎤`)**: Send voice notes rendered as sleek single-row proportional-width bars with animated waveforms.
- **Standalone File Cards**: PDFs, documents, spreadsheets, and archives render as crisp white WeChat file cards with color-coded type badges and one-tap **Download (`下载`)**.
- **Quote, React & Recall (`···`)**: Tap `···` beside any bubble to **Quote (`引用`)**, **React (`👍` / `🔥`)**, **Edit**, **Forward**, or **Recall** a message.

---

## 3. Private Audio & Video Calls

Click the **Voice Call (`📞`)** or **Video Call (`📹`)** icon in any direct or group chat header to start an end-to-end encrypted call.

![Active Video Call Banner in WeChat Chat Room](screenshots/03-e2ee-video-call.png)

- **Live Call Strip**: Toggle **Mute (`静音`)**, **Camera (`摄像头`)**, inspect or invite **Call Members (`通话成员`)**, or tap **Hang Up (`挂断`)**.
- **Incoming Call Banner**: Incoming calls appear at the top of the app with one-tap **Answer (`接听`)** and **Decline (`挂断`)** actions.

---

## 4. Group Chat Info (`群聊信息`): Member Grid & Quick Invites

Tap the **Group Info** icon in the top-right of any group chat to open the WeChat-style **Group Chat Info (`群聊信息`)** dialog:

![WeChat-Style Group Chat Info Member Grid](screenshots/04-openmls-group-security.png)

- **Avatar Member Grid**: View every member's rounded-square avatar and nickname, tap the dashed **`+`** tile to invite friends, or remove members in one tap.
- **Leave Group (`退出群聊`)**: Cleanly exit the group at any time.
- **Collapsed Security Details**: Forward-secret group encryption runs automatically in the background; advanced key refresh options stay tucked inside `安全详情`.

---

## 5. Discover (`发现`): One-Switch Offline Nearby Chat & Face-to-Face QR Card

Switch to **Discover (`发现`)** to chat with people around you **even on an airplane, on a mountain trail, or during a network outage** using Bluetooth and local Wi-Fi:

![Discover Tab: One-Switch Offline Nearby Chat and My QR Card](screenshots/05-nearby-mesh-bitchat.png)

1. **One-Switch Nearby Chat (`附近无网畅聊`)**: Flip the green switch on — your device automatically discovers nearby friends with zero technical setup.
2. **Nearby Public Lounge (`附近大家聊`)**: Jump into the local offline group room with people around you.
3. **My Face-to-Face QR Card & Scanner**:
   - Tap **My Face-to-Face QR Code (`我的面对面二维码`)** to display your personal QR business card;
   - Friends nearby can tap **Scan Nearby Friend (`扫一扫加身边好友`)** to add and verify you in person.
4. **More Offline Options (Collapsed)**: Power modes, store-and-forward courier relay, and BitChat compatibility remain available inside `更多无网连接选项` when needed.

---

## 6. Contacts (`通讯录`): Add Friends, Handle Lookup & Device-Change Alerts

Open **Contacts (`通讯录`)** to manage friends and start conversations in one tap:

![WeChat-Style Contacts List and Device-Change Safety Prompt](screenshots/06-contacts-trust-quarantine.png)

- **A–Z Directory, Quick-Index Gutter & Personal Business Card**: Friends are grouped alphabetically (`A–Z #`) with a right-hand quick-jump index bar; on desktop, selecting any contact displays their WeChat-style **Personal Business Card** with one-click **Message (`发消息`)** and **Voice Call (`语音通话`)** actions.
- **New Friends & Handle Lookup**: Add friends by short `wx_...` ID, face-to-face QR scan, or human-readable `name@domain.com` addresses.
- **Cloud Contact Sync (`云端通讯录同步`)**: Back up or restore your contact list with one click.
- **Device-Change Safety Reminder**: If a previously verified friend switches to an unrecognized device key, RelayChat displays a clear yellow safety card at the top and pauses messages to them until you tap **Confirm It's Them (`确认是本人`)**.

---

## 7. Me (`我`): Personal Card, Multi-Device QR Sync & Account Backup

Open **Me (`我`)** to view your profile card and manage security, devices, and backups:

![WeChat-Style Me Tab Profile Card and Clean Cell Groups](screenshots/07-settings-relays-devices-backup.png)

- **Profile Header & Status Pill**: Shows your avatar, nickname, friendly `wx_...` ID, and an interactive WeChat 8.0-style status pill (`🟢 在线`, `💻 工作中`, `☕ 休息一下`, `🏕 户外无网`).
- **Account & Lock Security (`账号与锁屏安全`)**: Set a screen-lock PIN and enable screenshot/app-switcher privacy protection.
- **Logged-in Devices (`登录设备管理`)**: Generate a QR code to sign in on your tablet or desktop, or sign out old devices remotely.
- **Chat & Account Backup (`聊天与账号备份`)**: Export a password-protected backup code before switching phones.
- **Network & Server Settings (`网络与服务器设置（高级）`)**: Collapsed by default with automatic connection enabled.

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

## 10. Frequently Asked Questions (FAQ)

### Q1: What if a message shows "Pending" or "Retry"?
- Your phone is temporarily offline. Messages are safely queued on your device and sent automatically as soon as internet or nearby Bluetooth connectivity returns, or you can tap **Retry (`重试`)** on the bubble.

### Q2: Why does RelayChat ask me to confirm a friend before sending?
- That friend's device key changed since you last verified them in person. To prevent impersonation, confirm with your friend and tap **Confirm It's Them (`确认是本人`)** on the yellow banner in **Contacts** or **Discover**.

### Q3: Can customer support recover my account if I lose my phone without a backup?
- **No.** RelayChat collects no phone numbers and stores zero account keys on central servers. Please create an encrypted backup under **Me → Chat & Account Backup** and keep your backup password safe.

> **For Developers & Security Auditors**: While the WeChat-inspired UI hides all protocol complexity from everyday users, every message and call is still powered underneath by **Nostr NIP-17/44/59 Gift-Wrap**, **IETF OpenMLS (RFC 9420)**, **Noise XX / BitChat v1 BLE Mesh**, and **AES-256-GCM SFrame media encryption**. See [System Architecture & Design](../architecture/system-architecture.md) for full cryptographic specifications.
