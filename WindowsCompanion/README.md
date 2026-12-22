# Skydive Windows Companion (experimental)

Control your own Windows PC from Skydive on your iPhone. The companion runs only while its visible window is open and must be armed locally. No Windows administrator access, cloud relay, port forwarding, WireGuard tunnel or Windows login credentials are required. Both devices must be on the same trusted local network. Phone-control mode retains its own existing setup.

## Use
1. Download and extract the Windows companion artifact from the same GitHub Actions run as the iOS IPA. Open `Skydive-PC.exe` on Windows 10/11. Alternatively, if uv is already installed, extract these source files and double-click `Start-Skydive-PC.bat`.
2. If Windows Firewall prompts, only allow private networks. Never expose port 8765 to the internet.
3. Select your PC's private IPv4 address (usually 192.168.x.x or 10.x.x.x), click **Arm local control**, and approve.
4. In the new Skydive app, sign in with your existing account. Tap **Control Windows PC** → **Scan PC pairing QR**. Allow camera and local network access. Scan the QR displayed on the PC (treat it like a temporary password; never share it with another person).
5. Tap **Start PC voice session** and explicitly consent to share. Say “open Spotify,” “scroll down,” or “switch to the browser.” Keep the phone app and Windows companion open. If the wrong adapter was selected, stop and select the correct private address. The PC must be unlocked; use the primary display.
6. Stop from either screen or close the companion window. Scan a fresh QR after stopping. Local authorization expires after 30 minutes, or 60 seconds after connection loss. Move your PC mouse to the top-left corner in an emergency (PyAutoGUI failsafe).

The phone connects using HTTPS with the ephemeral certificate pinned from the QR, a random bearer token, one session lease and rotating single-use frame identifiers. The QR is hidden before capture starts; the companion panel is masked in shared screenshots. The server itself does not contact a cloud service. The iPhone explicitly streams PC screen and its microphone to the same existing unofficial OpenAI voice session as phone mode. Do not share sensitive screens. There is no shell endpoint, clipboard endpoint, remote file transfer, background startup or persistent access. Provider confirmation is never automatically approved. Do not rely on the companion for sensitive/admin operations. The public-facing OpenAI protocol may change. Not a security audit or a substitute for Windows security.

Limitations: foreground phone session, primary display only, ASCII typing, fixed bounded shortcuts, no control of locked or secure desktops. Windows and iOS end-to-end testing on real hardware is still required.
