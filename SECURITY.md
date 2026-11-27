# セキュリティ / Security

弱い所（脆弱性）を見つけた時は、公開の Issue に書かず、GitHub の「Security › Report a vulnerability」（非公開の報告）から知らせてください。受け取ったら内容を確かめ、直した版を出してから公開します。

Please do not open a public issue for security problems. Use GitHub's private vulnerability reporting ("Security › Report a vulnerability") instead. We will confirm the issue, ship a fix, and then disclose it.

## 対象 / Scope
- iPhone アプリ（ControlApp）と Mac の受け手（ControlMac）の、組（ペアリング）・通信の暗号化・鍵の保管・入力の受け付け。
- Pairing, transport encryption, key storage and input acceptance in the iPhone app and the Mac receiver.

## 作り / Design
- 登録：Mac の QR は一回きりの鍵（32 バイト・5 分・最初の頼みが来た時点で使えなくなる）。iPhone と Mac は 16 バイトずつの乱数を交わし、HKDF-SHA256 で通信の鍵と確かめの 6 桁を作る。Mac で本人が番号を見比べて「登録する」を押した時だけ、その iPhone だけの鍵（32 バイト）を暗号の中で渡す。
- 通信：ChaCha20-Poly1305（数を 1 ずつ進める nonce・改ざんや並べ替えは切る）。鍵は Mac の Keychain（この Mac だけ）と iPhone の Keychain（この端末だけ）。
- 受け付け：Mac は登録した鍵のどれで最初の暗号文が開けたかで iPhone を見分ける。どれでも開けなければ何も受けずに切る。登録の途中の線からの入力は受けない。取り消すと、つながっている線もその場で切る。
- 記録：Mac の受け手は動きの量と時刻だけを残す（画面の中身・打った字・住所は残さない）。iPhone の操作の記録は既定で切で、入にしても端末の中だけ（どこへも送らない）。

- Registration: the Mac's QR code carries a single-use 32-byte key (5 minutes, consumed by the first request). Both sides exchange 16-byte nonces and derive the session key and a 6-digit confirmation code with HKDF-SHA256. Only after the user compares the codes and clicks "Register" on the Mac does the iPhone receive its own 32-byte device key, sent inside the encrypted channel.
- Transport: ChaCha20-Poly1305 with counter nonces; tampering or reordering closes the link. Keys are stored in the Keychain on each device (this-device-only).
- Acceptance: the Mac identifies the iPhone by which registered key opens the first ciphertext; if none does, nothing is accepted. Links in the middle of registration cannot send input. Revoking a device also drops its live connection.
- Logging: the Mac receiver logs only motion amounts and timings (no screen content, typed text or addresses). The iPhone's touch log is off by default and, if enabled, never leaves the device.

