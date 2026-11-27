# Control

**iPhone を Mac のトラックパッドとキーボードにするアプリ。** 入れておけば、MacBook のトラックパッドやキーボードが急に効かなくなっても、手元の iPhone で操作を続けられます。

> 状態：開発中（App Store には未公開・未審査）。動作の確認は iPhone SE（第 2 世代）・iPhone 17e と MacBook Air で行っています。

[English below](#english)

## できること

- **トラックパッド**：1 本指で動かす・たたいてクリック・2 回たたいてダブルクリック・たたいて置いたまま待ってからドラッグ。2 本指でスクロール（慣性つき）・右クリック・つまんで拡大縮小・回転。3 本指で Mission Control・デスクトップの切り替え（Mac の「トラックパッド」の設定に合わせる）。指先への震えで手応えを返します。
- **キーボード**：iPhone のキーボード、または iPhone につないだ Bluetooth キーボードの入力を Mac へ送ります。
- **Mac の受け手（ControlMac）**：メニューバーに常駐する小さなアプリ。iPhone から Bluetooth で直接受け取り、Mac のポインタ・クリック・スクロール・キーにします。Wi-Fi が無くても使えます。
- **なめらかさ**：iPhone で指が動いた時刻を一緒に送り、Mac 側で並べ直して等速で流します（Bluetooth の届き方のむらを消す）。ボタンを押す・放す直前には、遅らせていた動きを全部出してから押すので、押す位置は指の位置と同じです。
- **2 台で「小さなパソコン」**：1 台をトラックパッド、もう 1 台を画面（Mac の画面共有・ssh の端末）にして使えます。
- **ssh の端末・Mac の画面共有（VNC／Apple Remote Desktop の認証）**。

## 安全の作り

- iPhone は Mac に 1 台ずつ登録します。Mac の QR には 5 分・1 回だけ使える鍵しか入っていません。読んだ iPhone と Mac の両方に同じ 6 桁の番号が出て、Mac で「登録する」を押した時だけ、その iPhone だけの鍵が渡ります。登録していない端末からの入力は受けません。登録は Mac のメニューから 1 台ずつ取り消せます。
- 通信は暗号化し、組の鍵は各端末の Keychain に置きます（ソースや記録には書きません）。
- ssh の鍵は端末の中で作り、できる時は Secure Enclave（取り出せない所）に置きます。接続先のパスワードは Face ID／Touch ID の確認つきで守ります。
- Mac の受け手が使う許可は、アクセシビリティ（ポインタとキーを動かす）と Bluetooth だけです。
- 弱い所を見つけたら [SECURITY.md](SECURITY.md) の方法で知らせてください。

## 先に知っておくこと（できない事）

- **Mac の受け手を、先に入れて許可しておく必要があります。** トラックパッドもキーボードも効かなくなってから入れることはできません（許可を押す手段が無いため）。「入れておけば安心」は、この準備が済んでいることが前提です。
- 受け手はログインした後に動きます。**再起動の直後のログイン画面（FileVault の解除の画面を含む）では使えません**（macOS が、ログイン前にほかのアプリの入力を受け付けないため）。
- iPhone 単体で Bluetooth のマウス・キーボードとして Mac につなぐことは、iOS の決まりでできません。そのため Mac の受け手が要ります。

## 組み立て

- 要る物：Xcode 26 以降（Swift 6.2）・iOS 17 以降の iPhone・macOS 14 以降の Mac。
- iPhone のアプリ：`ControlApp.xcodeproj` を開き、Signing の Team を自分の物にしてビルド。
- Mac の受け手：`scripts/build_mac_receiver.sh`（`ControlKit` を `swift build -c release --product ControlMac` で組み、`~/Applications/ControlMac.app` に置いて署名します）。初回は「システム設定 › プライバシーとセキュリティ › アクセシビリティ」で ControlMac を許可します。
- 試験：`cd ControlKit && swift test`（指の動きの見分けを、乱数で作った人の触り方で数える模擬を含みます）。

## 部品とライセンス

[LICENSE](LICENSE) と [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を見てください。

---

<a id="english"></a>
## English

**Control turns your iPhone into a trackpad and keyboard for your Mac.** Keep it installed, and if your MacBook's built-in trackpad or keyboard suddenly stops working, you can keep going with the iPhone in your pocket.

Status: in development (not yet on the App Store).

- Trackpad: tap to click, double tap, tap-and-hold-then-drag, two-finger scroll with momentum, secondary click, pinch, rotate, three-finger Mission Control / Spaces (follows your Mac's trackpad settings), haptic feedback.
- Keyboard: sends input from the iPhone keyboard or a Bluetooth keyboard paired to the iPhone.
- Mac receiver (ControlMac): a small menu bar app that receives input directly over Bluetooth LE (no Wi-Fi needed) and turns it into pointer, click, scroll and key events. Motion is timestamped on the iPhone and replayed at an even pace on the Mac; button presses flush pending motion first so clicks land exactly where your finger is.
- Two-iPhone "tiny computer": one iPhone as the trackpad, the other as the screen (screen sharing via VNC/ARD and an SSH terminal).

Security: each iPhone is registered individually — the Mac's QR code holds only a single-use key valid for 5 minutes, both screens show the same 6-digit code, and the iPhone receives its own per-device key only after you click "Register" on the Mac; devices can be revoked one by one; unregistered devices are ignored; traffic is encrypted; keys live in the Keychain (SSH keys in the Secure Enclave when available). The Mac receiver only needs the Accessibility and Bluetooth permissions. See [SECURITY.md](SECURITY.md).

Limitations: the Mac receiver must be installed and granted Accessibility permission **before** your built-in input fails. It runs after login. It cannot operate the login window right after a restart, including the FileVault unlock screen. iOS does not allow an app to act as a standard Bluetooth HID mouse or keyboard, which is why the receiver is required.

Build: Xcode 26+ (Swift 6.2). Open `ControlApp.xcodeproj` for the iPhone app. Run `scripts/build_mac_receiver.sh` for the Mac receiver. Run `cd ControlKit && swift test` for the tests.
