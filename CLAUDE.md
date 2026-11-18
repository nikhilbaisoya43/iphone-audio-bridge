# iPhone Audio Bridge: working rules

## Commands (use these, don't retype long xcodebuild lines)
- `tools/dev.sh test`: all harnesses (tests/harness/*) against the real sources. Must print ALL PASS for every suite.
- `tools/dev.sh build`: driver + Mac helper + iOS app.
- `tools/dev.sh ship <version>`: build, test, install the app on the iPhone, build the .pkg and open it (one Mac password).
- Local settings live in `.dev.env` (TEAM, DEVICE), which is untracked. Xcode is at /Applications/Xcode.app. The CLT SDK does not match swiftc, so dev.sh sets DEVELOPER_DIR.
- Logs: `log stream --predicate 'subsystem == "com.hasslefree.iphoneaudio.helper"'`

## How to solve problems here
1. **Right method only.** Use official, supported APIs. Never work around an OS restriction such as MediaRemote, sandbox rules or entitlements. If Apple forbids something, say so and offer the legitimate options.
2. **On-demand only.** Anything not always needed starts when needed and stops when idle. This covers the mic, IO, polling, Bonjour browsing and timers. Prefer events and listeners to polling.
3. **Cheapest sufficient approach.**
   - Read the code or logs before guessing.
   - Make a small fix yourself.
   - Use one agent for a big independent chunk, and parallel agents only when their folders don't overlap.
   - Agents get exact gates and a scoped folder.
4. **Evidence before "done".** A change is done when `tools/dev.sh build` and `tools/dev.sh test` pass. Add a harness case for every bug fixed.
   - Say plainly what has not been tested on a device yet.
   - Device behaviour is verified only on the real iPhone and Mac.
5. **Batch device installs.** Each Mac install costs the user a password prompt, so group changes into one `ship`.
6. **Running process vs installed file.** After installing, make sure the new binary is the one running (postinstall restarts the helper).
7. **Don't change the wire protocol casually.** New features use capability bits in secHello/secAccept, and old peers must keep working.

## Layout
- `driver/`: C++ HAL plug-in (libASPL). Custom properties: conn, mius, ltcy, pcmo, pcmi.
- `mac-helper/`: menu bar app, window-style panel.
- `ios-client/`: iPhone app.
- `shared/`: protocol, secure link (CryptoKit), playout, codecs.
- `tests/harness/`: pure-logic harnesses.
- Running status and history: `../FEATURE_FLOW.md` (Hinglish).
