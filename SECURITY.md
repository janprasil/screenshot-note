# Security Policy

Screenshot Note apps are published by Performance4 s.r.o. (Husova 429, 373 67 Borek, Czech Republic).

Report vulnerabilities privately, either via GitHub (**Security → Report a vulnerability** on this repository)
or by e-mail to abuse@performance4.cz. Do not open public issues for security problems.
Expect a first response within 7 days.

Only the latest release is supported with security fixes. Security fixes are free for all users.

## iPhone link (local network)

The Mac listens on the local network only while an iPhone is paired or a pairing window is open; without them it
creates no listener and advertises nothing, so macOS does not ask for Local Network access. While listening it
advertises the Bonjour service `_snlink._tcp` (also peer-to-peer) with the computer name and a stable app identifier
(`mac` in the TXT record) so the paired iPhone can find it. Connections use TLS 1.2 with a pre-shared key from
pairing (ECDHE-PSK, ChaCha20-Poly1305); unauthenticated connections are closed after 15 seconds and at most four
run at once. Pairing keys are stored in the macOS Keychain. Builds with `SCREENSHOT_NOTE_LINK=0` contain no listener.

## Update signing

In-app updates (Sparkle) are verified with an EdDSA (Ed25519) signature on both
the appcast and each update archive. The public key is baked into release builds.
The private key is kept as a GitHub Actions secret with an offline backup; if it
is lost, existing installs cannot verify new updates until a build with a new key
is installed manually.
