# Testing playbook

How to actually run the tests for this stack, on what, and what will bite you. Testing a
softphone spans three repos, two hosts and a live network, and almost every constraint below
cost someone an afternoon to discover. **Read this before inventing a way to run something.**

- *What* to test against — providers, accounts, echo endpoints — is
  [`SIP-Test-Infrastructure.md`](./SIP-Test-Infrastructure.md).
- *How* to run it is here.

## 1. The four suites

| Suite | Repo | Kind | Runs on | Network |
|---|---|---|---|---|
| `verify-xcframework.sh` | `swift-pjsip` | shell, inspects the artifact | **macOS**, no simulator | none |
| `SwiftPJSUATests` (incl. `TLSTransportTests`) | `swift-pjsua` | XCTest, tool-hosted | **Simulator only** (§2) | none |
| `SwiftPJSUAKitTests` | `swift-pjsua` | XCTest, tool-hosted | **Simulator only** | none |
| `OffhookIntegrationTests` | `offhook` | XCTest, tool-hosted | **Simulator only** (§2) | **live SIP** |
| the app's auto-smoke | `offhook` | the app itself | Simulator **and device** | **live SIP** |

```sh
# swift-pjsip — 57 checks, no build state needed
swift-pjsip/scripts/verify-xcframework.sh swift-pjsip/.build-pjsip/output/PJSIP.xcframework

# swift-pjsua — 8 tests, offline
xcodebuild test -scheme swift-pjsua-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'

# offhook — LIVE, hits real registrars. Space runs out; see §5.
xcodebuild test -scheme Offhook -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:OffhookTests/OffhookIntegrationTests/test03_allConfiguredAccountsRegister
```

**Pre-grant the Simulator's TCC prompts** before an unattended run of the app (not needed for the
tool-hosted suites — they have no host app): otherwise the first mic/camera use stops on an
Allow dialog nobody is watching.

```sh
S=<sim-udid>                         # xcrun simctl list devices booted
xcrun simctl privacy $S grant microphone io.github.laconicman.offhook
xcrun simctl privacy $S grant camera     io.github.laconicman.offhook
```

## 2. Why nothing in the table runs XCTest on a device

An XCTest bundle is either **app-hosted** — injected into a host application, which XCTest
launches — or **tool-hosted** (historically "logic tests"), run by the `xctest` command-line
tool with no host app at all. Apple allows tool-hosted testing on macOS and the Simulator and
**not on device destinations**:

```
Cannot test target "X" on "device": Tool-hosted testing is unavailable on device
destinations. Select a host application for the test target, or use a simulator destination.
```

Both our XCTest bundles are tool-hosted, for different reasons:

- **`swift-pjsua`'s** are SwiftPM package tests. `Package.swift` has **no way to declare a
  host application** — the setting does not exist in the manifest API — so a package test
  target is tool-hosted by construction. There is no flag that fixes this; the only routes are
  an Xcode project wrapping the package, or moving the tests into a project that has an app.
- **`offhook`'s** could be app-hosted (it has an app) and currently is not.

### Making `OffhookTests` app-hosted — tried, and what stops it

In `project.yml`, adding the app as a dependency is all XcodeGen needs; it writes `TEST_HOST`
and `BUNDLE_LOADER` for you:

```yaml
  OffhookTests:
    dependencies:
      - target: Offhook          # <- this line is the whole change
      - package: swift-pjsua
        product: SwiftPJSUA
```

**Verified 2026-09-03: this generates correctly and then fails to link.** Hosting makes the
test bundle link `libpjproject.a` in a context that pulls in `ios_opengl_dev.o`, and
`SwiftPJSUA`'s `linkerSettings` do not carry the frameworks that object needs:

```
Undefined symbol: _OBJC_CLASS_$_CAEAGLLayer, _EAGLContext          -> OpenGLES
Undefined symbol: _OBJC_CLASS_$_UIView, _UIApplication, _UIDevice  -> UIKit
Undefined symbol: _OBJC_CLASS_$_MTLRenderPipelineDescriptor        -> Metal (MetalKit is not enough)
                  _OBJC_CLASS_$_GLView in libpjproject.a[22](ios_opengl_dev.o)
```

The app itself links because SwiftUI drags UIKit/Metal in anyway. The support-target pattern
(`SwiftPJSUA` carries the `-framework` flags for its consumers) is simply missing three of
them. **Two prerequisites before adopting hosting**, neither done:

1. add `OpenGLES`, `UIKit` and `Metal` to `SwiftPJSUA`'s `linkerSettings`, or stop compiling
   the OpenGL video device into the binary — `swift-pjsua` **TD-28**;
2. settle that **pjsua is process-global** — one engine per process, no restart. An app-hosted
   bundle runs inside the app, whose `PhoneModel` constructs its own `PJSUA` and installs the
   global event sink. The harness constructs a second one. Last writer wins on the sink, which
   happens to be the harness today. That is an accident, not a design.

Until then: **XCTest is Simulator-only here, and that is a constraint, not an oversight.**

## 3. Running on a device anyway

The app is the device harness. `OFFHOOK_AUTOSMOKE=1` runs start → register → dial, and the
other `OFFHOOK_*` variables (see `PhoneModel.init()`) supply the account, so no UI typing and
no test bundle is involved.

```sh
D=<device-udid>                      # xcrun devicectl list devices
xcodebuild build-for-testing -scheme Offhook -destination "platform=iOS,id=$D" \
  DEVELOPMENT_TEAM=WEJF495R4D
xcrun devicectl device install app --device $D \
  ~/Library/Developer/Xcode/DerivedData/Offhook-*/Build/Products/Debug-iphoneos/Offhook.app
xcrun devicectl device process launch --device $D --console \
  --environment-variables '{"OFFHOOK_AUTOSMOKE":"1",
    "OFFHOOK_REGISTRAR":"iptel.org;transport=tls","OFFHOOK_USERNAME":"…","OFFHOOK_PASSWORD":"…"}' \
  io.github.laconicman.offhook
```

Four things that will stop you, in the order you will hit them:

- **`The developer disk image could not be mounted`** — the device is **locked**. Nothing to
  debug; unlock it and turn auto-lock off. Developer Mode being enabled is separate and is not
  what this message means.
- **`Signing for "Offhook" requires a development team`** — `project.yml` sets
  `CODE_SIGN_STYLE: Automatic` but no team, deliberately. Pass `DEVELOPMENT_TEAM=…` on the
  command line or set it once in `Config/Local.xcconfig` (git-ignored) rather than committing one.
  `WEJF495R4D` is the team Offhook is signed with.
- **`OFFHOOK_REGISTRAR` is a bare host, not a URI.** The app builds `sip:<user>@<registrar>`
  itself, so `sip:iptel.org;transport=tls` yields `sip:offhook@sip:iptel.org` and
  `PJSIP_EINVALIDURI`. Pass `iptel.org;transport=tls`.
- **`bind() error: Address already in use`**: only when `OFFHOOK_PORT` pins a port; see §4.

Terminate between runs (`devicectl device process terminate --pid …`); a live app keeps
re-registering every 60 s.

To read what the app logs, live or after iOS has killed it, see §9.

## 4. Port 5060 is not yours on a real phone

`PJSUA.start()` is fail-fast (TD-18): if one listener cannot bind, the whole engine throws.
On a real device that is a live hazard, because **5060 is the IANA SIP port and any installed
softphone holds it** — a registered client must, to receive inbound INVITEs.

Measured on PavP, 2026-09-03, with **zero** Offhook processes running:

| port | result |
|---|---|
| 5060 | `bind() error: Address already in use [status=120048]`, engine start fails |
| 5062 | UDP + TCP bind, TLS listener up, registration 200 OK |

So it is genuine, port-specific occupancy — not a sandbox denial (that would be `EACCES`),
and not our own leftover. `devicectl device info apps --include-all-apps` found **three SIP
clients installed**: AlloPhone (`ru.alloincognito.sip1`), MizuPhone (`com.mizu-voip.mizuphone`)
and MobileVOIP (`com.mobilevoip.MobileVOIP`).

**iOS gives you no way to name the holder.** There is no `lsof`/`netstat` for a
non-jailbroken device and the sandbox hides other processes' sockets. The two things that do
work are exactly what was done above: enumerate installed apps for SIP clients, and bind-probe
from your own app to find which ports are free.

**So Offhook binds ephemeral UDP/TCP ports by default**, and `OFFHOOK_PORT` only pins one (e.g.
`5060` to reproduce this). Ephemeral ports are correct for a client anyway; a fixed 5060 only
matters for unsolicited inbound SIP, which a mobile UA gets via push, not by squatting the IANA
port. The default can't be an opt-in variable: iOS gives an app it launches for a VoIP push no
environment (§9).

## 5. Live-run etiquette

- **Space runs out.** These are other people's free registrars.
- **A provider 408 is weather, not a bug** — the suite tolerates it for accounts on slots ≥ 3
  and hard-fails only for the ACC1/ACC2 loopback pair.
- **Never probe bad credentials against the loopback pair.** Flexisip answers the *correct*
  password with 403 for minutes after one failed attempt. `test02` deliberately uses a made-up
  username on a slot ≥ 3 domain.
- **`test05` classifies rejections.** 403/429/480/486/500/503/603 skip with the code named;
  anything else disconnecting a leg fails. 408 skips too but is named separately — no answer
  at all is a different event from a server saying "no", and merging them hides real
  regressions.
- Credentials come from the environment first, then `../secrets/test-accounts.env`, which lives
  outside the repo. Never commit them, never echo them into a log.

## 6. Caveats that are not bugs

| What you see | What it is |
|---|---|
| `Build input file cannot be found: …CallLifecycleObservationTests.swift` | `Offhook.xcodeproj` is **generated and gitignored**. Run `xcodegen generate` after switching branches — the checked-out project is from whichever branch generated it last. |
| `RTP socket bind() at 0.0.0.0:400x error: Address already in use`, repeatedly | Normal. `acc->next_rtp_port` is a **per-account** cursor starting at `media_cfg.port` (4000), and `test05` runs two accounts in one process, so the second account's first attempts land on ports the first already holds. `pjsua_media.c` walks up by 2, `RTP_RETRY == 100` times. The only real problem is that the retry logs at `PJ_PERROR(1, …)` — **error level inside a normal allocation walk**. Eight legs occupy 4000–4014. |
| `198.18.0.1` as the local address, on the Mac *and* the phone | A **VPN tunnel**, not a LAN address — `utun4` on the Mac, Psiphon on the device. 198.18.0.0/15 is RFC 2544 benchmarking space that VPN clients like. Every live result recorded so far is a *VPN-on* result; VPN-off is untested (§7). |
| `IP address change detected for account 0 (… --> …). Updating registration (using method 4)` | Working as designed. See §7. |
| `dig`/`host` time out while the app resolves fine | Both talk to a nameserver directly and a full-tunnel VPN breaks that. Use `dscacheutil -q host -a name <host>`, which asks the resolver the app uses. |
| Simulator: `pjsua_aud.c Unable to open sound device` (`status=506637`/`450851`), `AUIOClient_StartIO failed (-66637)`, `AQMEIO timed out`, host `coreaudiod` logging `skipping cycle due to overload`; the call ends ~1 s after dialing | The **Mac's** audio is wedged, not the app (seen 2026-10-29 after it had worked hours earlier; `coreaudiod` at 40 % CPU for weeks). `sudo killall coreaudiod` *and* quit/reopen Simulator.app; if it persists, reboot the Mac. Granting mic/camera TCC (§1) does not help. With CallKit in the loop the `CXCall` dies ~200 ms after `CXStartCallAction` as well, so no engine-side fallback rescues the Simulator leg. |
| several different `Executed N tests` lines from one `swift-pjsua-Package` run | `xcodebuild` prints a total per *suite*, per *bundle* and per *run*. The package has **8 tests in `SwiftPJSUATests`** (6 of them `TLSTransportTests`) and **8 in `SwiftPJSUAKitTests`**. Read the last line, or use `-only-testing:`. |

## 7. Contact rewrite, and what is still untested

On the device the registrar was reached through a VPN, so the Contact pjsua put in the REGISTER
(`198.18.0.1:56128`) was not the address the packet arrived from. Observed:

```
REGISTER … Contact: <sip:offhook@198.18.0.1:56128>
SIP/2.0 401 Unauthorized                     ← Via carries received=72.57.78.66;rport=42288
IP address change detected for account 0 (198.18.0.1:56128 --> 72.57.78.66:42288)
        Updating registration (using method 4)
REGISTER … (authenticated, corrected Contact)
SIP/2.0 200 OK → registration success, re-register in 60 s
```

**Method 4 is `PJSUA_CONTACT_REWRITE_ALWAYS_UPDATE`**, and the detail worth keeping is *when*
it fired: `pjsua_acc.c` calls `acc_check_nat_addr(acc, PJSUA_CONTACT_REWRITE_ALWAYS_UPDATE, …)`
on any final response **with code ≥ 400** — here the 401 challenge. Without that flag the
rewrite waits for a 2xx. So pjsua learned the public mapping from the *challenge* and the very
first authenticated REGISTER already carried the right Contact: one round trip saved, and no
window in which the registrar holds a binding pointing somewhere unroutable. The default
`contact_rewrite_method` is `NO_UNREG(2) | ALWAYS_UPDATE(4)`, so this is stock behaviour, not
something we configured.

**Still untested, and worth a deliberate run:**

- **VPN off.** Everything above is a VPN-on result on both hosts. Off, the phone gets a
  carrier-NAT or Wi-Fi mapping instead, which is the topology real users are on — and carrier
  NAT rebinds far more aggressively than a tunnel, which is what the rewrite path exists for.
- **Cellular vs Wi-Fi**, and the handover between them (the M2 IP-change milestone).
- **A device-to-device call.** Everything so far is loopback through a registrar in one process.
- **XCTest on a device** — blocked on §2's two prerequisites.

## 8. Proving a pjproject memory bug

We file upstream defects often enough that this is a standing capability, not a one-off. For a
memory-safety claim an argument from source is not currency — **an ASan trace is**. Maintainers
merge a reproduction; they debate a reading. Everything below was derived the hard way while
confirming [#5241](https://github.com/pjsip/pjproject/issues/5241) / PR
[#5240](https://github.com/pjsip/pjproject/pull/5240).

### Never build ASan in the working tree

`pjproject/` is normally mid-PR (Darwin TLS work, several branches in flight) and a sanitizer
build clobbers every `.a` in it. Use a throwaway worktree instead, and remove it after:

```sh
cd pjproject
git worktree add /tmp/pj-asan HEAD          # use the session scratchpad, not /tmp, in practice
cd /tmp/pj-asan
CFLAGS="-g -O0 -fsanitize=address -fno-omit-frame-pointer" LDFLAGS="-fsanitize=address" \
  ./configure --disable-video --disable-sound --disable-ssl --disable-libsrtp \
    --disable-opencore-amr --disable-speex-codec --disable-gsm-codec --disable-ilbc-codec \
    --disable-libwebrtc --disable-speex-aec --disable-resample --disable-g7221-codec
make dep && for d in pjlib pjlib-util pjnath pjmedia pjsip; do make -C $d/build -j8; done
git worktree remove --force /tmp/pj-asan    # afterwards, and check `git worktree list`
```

The `--disable-*` list is purely to cut build time; none of it affects pjsip-layer behaviour.

### Four things that will bite you

- **A standalone harness needs configure's defines by hand.** They are generated, not in the
  headers, so linking a one-file reproducer against the built `.a`s fails with *"Endianness must
  be declared for this processor"* until you pass
  `-DPJ_AUTOCONF=1 -DPJ_IS_LITTLE_ENDIAN=1 -DPJ_IS_BIG_ENDIAN=0`.
- **Module init order, and one non-obvious assert.** A bare pjsip harness needs
  `pjsip_ua_init_module()` → `pjsip_inv_usage_init()` → `pjsip_100rel_init_module()` →
  `pjsip_timer_init_module()`. `pjsip_inv_usage_init()` **asserts `on_state_changed` is
  non-NULL**, so a no-op callback is mandatory even if you never look at a state.
- **The caching pool hides pool-lifetime bugs, and this is the big one.**
  `cpool_release_pool()` only calls `pj_pool_destroy_int()` when the pool's capacity exceeds the
  largest cached size (64 KiB) or `max_capacity` would be exceeded. Otherwise it is just
  `pj_pool_reset()` and recycled — the first block is retained unscrubbed, stale reads return
  their correct former values, and **ASan sees nothing**. Force a real free: `max_capacity` 0 in
  a standalone harness, or `pj_pool_alloc(pool, 128*1024)` to push it past the bound in an
  in-tree test. Miss this and you will conclude a real bug is not there.
- **`mod_inv` is a process-wide singleton.** `pjsip_inv_usage_init()` registers a static module,
  and `inv_offer_answer_test` skips its own init if the id is already set. Initialising it from
  another test file with placeholder callbacks means the offer/answer test never receives its
  events and **hangs** rather than failing. Put INVITE-layer tests in
  `inv_offer_answer_test.c`, where the real callbacks are already installed.

### Running

```sh
pjsip/bin/pjsip-test-$(target) -w 0 -l 0 dlg_core_test inv_offer_answer_test
```

`-w 0` disables workers so logs attribute correctly. Name the suites you want: `tsx_uac_test` and
`tsx_uas_test` wait on real retransmission timers and take tens of minutes under ASan, while
`dlg_core_test` + `inv_offer_answer_test` together are about 8 seconds. pjproject already runs
`pjsip-test` under ASan in CI (`.github/workflows/ci-linux.yml`), so a test that fails this way
locally will fail there too — which is the whole point of shipping one with a bug report.

## 9. Reading the device from the Mac

What a session on the Mac can read from a phone running a debug build, and how. Verified
2026-10-05 on an iPhone 16 Pro (iOS 26.6.2) with Xcode 27 (`devicectl` 642.16). Design and
privacy rules: [Design](./Design.md), "Logging".

| Source | Unified log | Debug builds also |
|---|---|---|
| Offhook (`PhoneModel.note`, scene phase) | subsystem = bundle ID; categories `app`, `engine`, `accounts`, `calls`, `push` | `Documents/offhook.log` (+ `.1` rotated) |
| SwiftPJSUAKit | subsystem `io.github.laconicman.SwiftPJSUAKit` | `Documents/offhook.log` |
| pjsip, via the engine's `logSink` | category `pjsip`, level mapped below | `Library/Caches/Logs/sip-<UTC>.log` |

One predicate reads all of it: `subsystem BEGINSWITH "io.github.laconicman"`.

| pjsip level | OSLog type | Kept by the unified log | Measured |
|---|---|---|---|
| 0 fatal | fault | on disk | — |
| 1 error | error | on disk | in `log collect` |
| 2 warning | default | on disk | — |
| 3 info, 4 debug (4 = whole SIP messages) | info | memory only | `log collect` kept the newest 11 of 39 for one launch |
| 5–6 trace | debug | not kept | not in the `--console` mirror either; read the SIP file |

The SIP file has every level. Lines pjsip writes before `pjsua_init()` (pjlib init, endpoint
creation) go to stdout only; neither the sink nor pjsua's own log file ever sees them.

### Live: launch with the console attached

```sh
D=<device-udid>                      # xcrun devicectl list devices
xcrun devicectl device process launch --device $D --console --terminate-existing \
  --environment-variables '{"OS_ACTIVITY_DT_MODE":"YES"}' \
  io.github.laconicman.offhook 2>&1 | tee offhook-console.log
```

`OS_ACTIVITY_DT_MODE=YES` makes the unified log mirror `Logger` lines to stderr. On the device
it mirrored every default, info and error line and no debug lines (pjsip levels 1, 3 and 4 all
arrived; level 5 never did). Private values arrive in clear, because the mirror renders inside
the process.
`--console` connects the app's stderr to the terminal. An agent runs this in the background into
a file and reads the file. Lines look like this; the category shows and the subsystem doesn't:

```
2026-10-05 23:10:58.709812+0300 Offhook[27612:14930888] [accounts] registering sip:u22@192.168.100.4:5062…
```

The console stays attached while the app is in the background, so a **warm** push (app
suspended, not killed) streams live: `[app] scene background` → `[VoIPPushHandler] VoIP push: …`
→ `[VoIPPushHandler] VoIP push reported to CallKit as …` → `[push] VoIP push — waking the engine
(running)` → `[engine] evt: ipchange …` → `[pjsip] … REGISTER`.

It cannot attach to a process iOS starts itself. A **cold** push launch has no console, and no
environment variables either, so `OFFHOOK_*` hooks don't apply to it.

### Live on a running app, or a cold push launch: `idevicesyslog`

`idevicesyslog` (libimobiledevice, Homebrew) streams the device log live over usbmuxd — no
sudo, and it is *not* a per-process attach, so it covers processes iOS launches itself.
Verified 2026-12-22 on iOS 27.2.1, device paired over the network (`-n` is required then):

```sh
idevicesyslog -u $D -n --no-colors -p 'Offhook|callservicesd|pkd|apsd|InCallService|donotdisturbd'
```

- `-p` takes `|`-separated process names. `Offhook` alone gives the app's `os_log` — lines
  arrive as `Offhook(Offhook.debug.dylib)[pid] <Level>: …` plus in-process frameworks
  (CallKit's "asked to report a new incoming call" / "Received CSD reply", CallKit,
  RunningBoardServices state changes). There is no subsystem/category column; filter by
  process and message text (`-m`).
- Adding the daemons shows the whole push pipeline live: `apsd` delivery →
  callservicesd's `CSDVoIPProcessAssertion`, VoIP payload hand-off, "Successfully launched
  application", `reportNewIncomingCallWithUUID`, the commtrustd/IncomingCallFilter verdict —
  the system's side that used to need a 271 MB archive. One VoIP push produced ~2.4k lines
  across those processes; unfiltered the device emits ~4k lines/s.
- `-q`'s quiet list hides most daemons (`callservicesd`, `apsd`, `runningboardd`,
  `SpringBoard`, `kernel` are all on it) — do not combine `-q` with daemon hunting.
- `<private>` redaction matches the unified log; dynamic values stay masked, same as
  `log show`.
- A stream started *before* the push catches the cold launch: send the push while it runs.

On the simulator: `SIMCTL_CHILD_OS_ACTIVITY_DT_MODE=YES xcrun simctl launch --console-pty …`,
or `xcrun simctl spawn <sim> log stream --level debug --predicate 'subsystem BEGINSWITH "io.github.laconicman"'`.

### After the fact: the SIP file (no sudo, nothing to install)

```sh
xcrun devicectl device info files --device $D --domain-type appDataContainer \
  --domain-identifier io.github.laconicman.offhook --subdirectory Library/Caches/Logs
xcrun devicectl device copy from --device $D --domain-type appDataContainer \
  --domain-identifier io.github.laconicman.offhook --source Library/Caches/Logs \
  --destination device-logs
grep '^[0-2] ' device-logs/sip-*.log  # the pjsip level leads each entry: warnings and worse
```

One file per launch, newest five kept, written line by line, so a run iOS killed loses nothing.
A whole SIP message is one entry: the level leads its first line and the rest follow as written.
It is the quickest answer to "what did the engine do on that push". On its first use it showed
why a cold push launch never registered: `bind() error: Address already in use [status=120048]`.
A push launch has no `OFFHOOK_PORT=0`, so the engine tried 5060 (§4). Fixed since: ports are
ephemeral by default.

### After the fact: `Documents/offhook.log` (debug builds, no archive)

`FileLogMirror` polls `OSLogStore` for this process once a second and appends every
`io.github.laconicman*` line — app and Kit categories alike — to `Documents/offhook.log`
(`offhook.log.1` keeps the previous 4 MB generation). It starts at launch, so a **cold push
launch's** lines are captured too, where `--console` cannot attach, and flushes on
backgrounding so a kill loses under a second rather than the poll interval. It sees what the
unified log keeps — debug-level lines are memory-only and may not reach the file (the app's
categories all log at `.default` and above). The `pjsip` category is
skipped: the SIP file already has it at every level. Pull it like `accounts.json`:

```sh
xcrun devicectl device copy from --device $D --domain-type appDataContainer \
  --domain-identifier io.github.laconicman.offhook --source Documents/offhook.log \
  --destination offhook.log
```

Same privacy rules as the unified log: a Kit value logged `.private` arrives as
`<mask.hash: '…'>` — still enough to correlate two pushes for one call. It cannot see the
*system's* side (callservicesd, CallKit refusals, RunningBoard) — for that, the archive below.

### After the fact: the app's own lines

For the system side, or for a build without the mirror, the device's unified log holds the
only copy of the app's lines. The app can't read lines from an earlier process: on iOS
`OSLogStore` is `.currentProcessIdentifier` only.

- **`sudo log collect` works** and needs your password, so the owner runs it:

  ```sh
  sudo log collect --device-udid $D --last 10m --output cold.logarchive    # ~220 MB for 10 min
  log show --archive cold.logarchive --info --debug --style compact \
    --predicate 'subsystem BEGINSWITH "io.github.laconicman"'
  ```

  It returned a whole cold push launch: `launch` with no `scene` line after it (iOS started the
  app in the background), the Kit's receipt and report, `waking the engine (idle)`, and
  `start failed: PJSUAError(120048: Address already in use)`. A value the Kit logs as private
  shows as `<mask.hash: '…'>`.

  The ~270 MB is mostly not yours: `dsc/` inside the archive is a ~185 MB persistent system
  database shipped in every pull, and the rest is the *whole device's* unified-log history —
  `--last` does not shrink the tar. Deleting `dsc/` before `log show` is safe and roughly
  halves the work; there is nothing to rotate or split on our side.
- **`xcrun devicectl device sysdiagnose` does not work here.** Every call, `--dry-run-only`
  included, fails with `CoreDeviceCLISupport.DiagnoseError error 0`, whether the phone is locked
  or not.

### Considered, not adopted yet

- **libimobiledevice `idevicesyslog` `archive PATH`** — same device, same session: produces a
  `.logarchive` equivalent to `log collect` (~255 MB), app lines recovered with
  `log show --archive` + the subsystem predicate. Works, but no smaller than `log collect`.
  Trust note: the usbmuxd pairing it uses can also back up the phone and install apps, so you
  are trusting the Homebrew build.
- **pymobiledevice3** (GPL-3.0, Python). `syslog live` produced 0 bytes and hung silently —
  its iOS 17+ developer services need a tunnel, which needs sudo. Not usable here; the
  idevicesyslog relay covers the same ground without one.
- **Console.app** shows the device live, but it is a GUI, which an agent can't drive well.
