# CHANGELOG

## [Unreleased]

### Bug Fixes
- **Session Facts Carry the Active Call (Call Report V2)**: `socket_closed`, `socket_failed`, untokenized session `error` and `network_changed` records raised while a call is live are stamped with that call's `call_id` through the shared fan-out (JS parity), and the network transition now dedupes unchanged states and names its trigger (`initial`/`offline`/`online`/`connection_change`), so the offline edge is reported explicitly.
- **`media_permission` per Call Attempt (Call Report V2)**: the SDK records `media_permission {kind: microphone, granted, after_recovery}` once per call attempt (outbound invite, inbound answer, recovery reattach) before the requesting/answering transition, stamped with that call's `call_id`. An undetermined permission is requested only on the outbound invite, where the microphone is first engaged, so CallKit answer prompt timing never changes.
- **Recovering Calls Are Not Terminal (Call Report V2)**: a dropped call now reports `call_state: recovering` instead of `hangup`; the segment ends `network_lost` with RECOVERY_ON_TIMER_EXPIRE(102) and the `sdk:reconnection-timeout` initiator only when recovery gives up at the reconnection timeout, a recovery reattach ends the previous segment `network_lost`/NORMAL_CLEARING with the `sdk:attach-recovery` initiator, and the reconnect-timeout client error is no longer re-recorded call-less right after `call_ended` (the app-facing error is unchanged).
- **Server BYE Before Answer (Call Report V2)**: the terminal `call_state` records (`hangup`, `destroy`) are emitted before `call_ended` so they reach the report, the invite reply moves the report from `requesting` to `trying`, and a server `telnyx_rtc.bye` carries `extra.hangup_initiator: "remote:telnyx_rtc.bye"` with `end_reason: remote_hangup`. A hangup for an already-ended call sends no second BYE (no more `-32002` error noise), and the CallKit end for a call that already ended is demoted from error to warning.
- **Mic Permission Denial Ends the Call (Call Report V2)**: a denied microphone records `media_permission granted:false` with the coded 42001 error and a coded `error` event on the call's report, and the call ends cleanly with `call_ended end_reason: failed` carrying that error. The denial is not pushed to the app-facing error callback: apps treat a call-less error during call creation as a session failure.
- **Decline Delivers Its Terminal `call_ended rejected` (Call Report V2)**: `TxClient.disconnect()` retires every live call before the telemetry owner parks, and the disconnect park is deferred behind a bounded flush window under a UIKit background task (app-extension safe), so a fast decline of an incoming call from the background delivers its `call_ended rejected` instead of leaving it queued until a reconnect that never comes.

### Added
- **CallKit Audio and Interruptions (Call Report V2)**: the report now logs whether turning call audio on or off worked (`callkit_audio_activation_result`, with the error if it failed) and audio session interruptions (`audio_session_interruption`). These and the existing `callkit_audio_activation` carry the live call's `call_id`.
- **Missed-Push Correlation**: Push-family observations produced for a `Missed call!` / `Answered Elsewhere` cleanup push now carry `extra.incoming_push_id` with the push_id of the earlier `incoming_call` delivery of the same call, so the backend can link both deliveries. The correlation is persisted (UserDefaults suite `com.telnyx.callreportv2.pushids`, at most 32 calls, 24-hour expiry) and omitted when unknown; no raw payloads, tokens, or caller identifiers are stored.
- **Report a Push-Ended CallKit Call**: Added `TxClient.reportPushCallEnded(callId:reason:)`. Hosts should call it when a `Missed call!` / `Answered Elsewhere` VoIP push ends a CallKit call the SDK still tracks, because CallKit's `reportCall(with:endedAt:reason:)` produces no provider delegate callback. The SDK terminalizes the call through its single idempotent end path, so Call Report V2 emits exactly one `call_ended` with `answered=false` and a cancelled-before-answer classification, the call state reaches DONE, and the app receives the single DONE/`onRemoteCallEnded` pair. Unknown call IDs, repeated calls, and calls already ended locally or by the server are no-ops. The demo app reports the missed-call push through the new API.
- **Published Call Report V2 Runtime**: The SDK now consumes the published `TelnyxSharedModule` 0.2.4 (CocoaPods and SwiftPM) instead of a local-only `LocalArtifacts` XCFramework, and requests the shared runtime's protobuf wire format explicitly. `TELNYX_KMP_LOCAL=1` still opts a development checkout into the locally built framework. `TxConfig.enableCallReportsV2` is enabled by default alongside V1 call reports; set it to `false` to opt out.
- **Shared Module 0.2.10**: The SDK consumes the published `TelnyxSharedModule` 0.2.10 release (SwiftPM), which adds the `login_failed` end-reason mapping and the `media_permission` event payload to the shared Call Report V2 contract. No host behavior change.
- **Shared Module 0.2.9**: The SDK consumes the published `TelnyxSharedModule` 0.2.9 release (SwiftPM), where a pre-login `1000 telemetry_disabled` close turns telemetry off exactly like `telemetry_control {"enabled": false}` — no reconnect or retry, queued telemetry dropped, one local debug log. The runtime status (`sends_to_server`, `disabled_by_server`) is authoritative per owner and never resets for the SDK instance.

## [4.3.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.3.0) (2026-12-11)

### Breaking Changes
- **Swift Package Manager Only**: The SDK is now distributed through Swift Package Manager only. Starting with 4.3.0, new versions are no longer published to CocoaPods; existing pod versions remain available. Add the SDK with `https://github.com/team-telnyx/telnyx-webrtc-ios` in Xcode or `Package.swift` ([#435](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/435)).
- **Telnyx WebRTC Build**: The SDK now uses Telnyx's own build of Google WebRTC (`team-telnyx/ios-webrtc-library` 150.0.1, module `TelnyxWebRTC`) instead of `stasel/WebRTC`. Its Objective-C classes carry a `TNX` prefix so they cannot collide with another WebRTC framework in your app. `TelnyxRTC` exports the usual names (`RTCIceServer`, `RTCPeerConnection` and so on) as type aliases, so apps that only `import TelnyxRTC` compile unchanged. If your app has `import WebRTC` only for these types, replace it with `import TelnyxRTC` ([#451](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/451)).

### Enhancements
- **Call Recovery on Cellular Radio Changes**: The SDK now observes cellular data changes that `NWPathMonitor` does not report. A dual-SIM data line switch reconnects and reattaches active and held calls, as a Wi-Fi/cellular switch does. A radio technology change, such as LTE to 5G, first probes signaling and samples inbound RTP, and restarts ICE or reattaches only if signaling or media has stopped, so healthy calls are not interrupted ([#447](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/447)).
- **ICE Restart Media-Path Diagnostics**: Call reports now include correlated before/after ufrag and RTP counter snapshots around each ICE restart. These are diagnostic only and do not change recovery ([#447](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/447)).

### Bug Fixes
- **ICE Restart With Trickle ICE**: The ICE restart offer is now sent when trickle ICE is enabled. Previously the candidate-wait timer never fired, so every ICE restart timed out after 15 seconds and fell back to a reattach ([#447](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/447)).
- **Failures During a Signaling Probe**: A peer-connection or ICE failure, or a sustained disconnection, that arrives while a signaling probe is pending is now held and recovered once the probe resolves, instead of being dropped. A held disconnection is discarded if the peer reconnects first ([#447](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/447)).
- **Network Updates After Monitoring Stops**: `NetworkMonitor` now ignores path updates delivered after `stopMonitoring()` ([#447](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/447)).
- **Push Routing and Reconnect Session Identity**: Fresh credential and token logins no longer send `sessid` or `attach_call`, so they cannot inherit push routing or attach state from an earlier push. The reconnect routing ID is discarded when the region or environment changes, including regional fallback, and kept on same-region reconnects. Stale socket callbacks, queued reconnects and delayed declines can no longer replace a newer connection ([#437](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/437)).

### Demo App
- **Swift Package Manager Dependencies**: The demo app now gets Firebase, Reachability and the SDK through Swift Package Manager, and builds against the SDK source in the checkout. Open `TelnyxRTC.xcodeproj`; no CocoaPods workspace is needed ([#435](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/435), [#449](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/449)).

## [4.2.4](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.2.4) (2026-11-12)

### Bug Fixes
- **CallKit Speaker Button**: Restored `.allowBluetoothA2DP` and `.mixWithOthers` to the call audio session options and applied the same options as WebRTC's default audio configuration, so the CallKit speaker button no longer switches back to off after being tapped. This changes call audio options for all SDK consumers ([#431](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/431), GH [#377](https://github.com/team-telnyx/telnyx-webrtc-ios/issues/377)).
- **Inbound Call Quality Metrics**: Set `Call.debug` and `Call.enableQualityMetrics` *before* `Call.configureStatsReporter()` in `Call.answer(customHeaders:debug:completion:)`, so inbound calls answered with `debug: true` create their stats reporter and `onCallQualityChange` fires as expected. The previous ordering left `statsReporter` nil for inbound calls (outbound and attach paths were unaffected) ([#418](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/418), GH [#378](https://github.com/team-telnyx/telnyx-webrtc-ios/issues/378)).
- **NetworkMonitor Lifecycle Across `TxClient` Instances**: The shared `NetworkMonitor` now supports multiple observers, so overlapping `TxClient` instances each receive network-state changes, and deinitializing or disconnecting one client no longer stops network monitoring for the others ([#417](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/417), GH [#374](https://github.com/team-telnyx/telnyx-webrtc-ios/issues/374)).
- **VoIP Push Token Rotation Cleanup**: Remember the last PushKit registration in device-only Keychain storage and, after a later `connect()` reaches `REGED` with a different token, disable that exact previous registration so the device stops receiving duplicate pushes. Cleanup is best effort and does not affect other devices ([#408](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/408)).

### CI
- **Linear Release Sync**: The release workflow now syncs each release to Linear and marks it complete once the GitHub release is created ([#430](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/430)).

## [4.2.3](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.2.3) (2026-11-03)

### Enhancements
- **iOS SDK Signaling Identity**: Emit `mobile_sdk_name=webrtc-ios` and `mobile_sdk_version` on the supported signaling messages while preserving the existing `User-Agent` formats, enabling consistent SDK attribution across login and call flows ([#420](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/420), [#421](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/421)).
- **Call Setup Timings in Call Reports**: Inbound and outbound call reports now include a `[CallTimings]` breakdown of call setup (peer creation, SDP, ICE, DTLS, ringing, answer, and call active), in the same log format as the JS and Android SDKs ([#409](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/409)).
- **Call Reports for Calls That Never Become Active**: Missed, rejected and failed calls now send a call report with their logs, as the JS SDK does. Previously no report was sent when no stats had been collected ([#409](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/409)).

### Bug Fixes
- **Native CallKit Call Waiting**: Allow CallKit to answer a waiting call while another call is active, held, or awaiting its hold acknowledgment, and route overlapping asynchronous answer completions to the correct call and CallKit action ([#423](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/423)).
- **Stale CallKit Answer on the Next Push Call**: Scope pending CallKit answers by call UUID so an abruptly ended call's action cannot auto-answer a later unrelated call, while preserving a legitimate answer made before `processVoIPNotification` for its matching call ([#427](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/427)).
- **Termination-Intent Preservation on Socket Down**: Prevent a locally ended call from being restored by a later `attach_call=true` login, retain pending BYEs across disconnects, and deliver them after automatic network recovery even when no stale ATTACH arrives ([#425](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/425), [#429](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/429)).

### Testing
- **Credential-Free Pull Request Checks**: Separate credential-free pull-request tests from live integration coverage and clean up temporary integration resources reliably ([#410](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/410)).

## [4.2.2](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.2.2) (2026-10-05)

### Bug Fixes
- **Consecutive VoIP Push Handling**: Tear down an unresolved push placeholder before storing the next push configuration and connect with that configuration directly, preventing a nil force-unwrap crash when duplicate or rapid VoIP pushes arrive after the first socket connects ([#414](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/414)).
- **Inbound Call Acceptance Serialization**: Serialize CallKit answer ownership across the client and make in-flight call answering idempotent, preventing duplicate or concurrent answer attempts while releasing ownership when setup fails or a call ends ([#407](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/407)).

## [4.2.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.2.1) (2026-09-24)

### Bug Fixes
- **CallKit Audio Recovery**: Made CallKit audio activation and deactivation idempotent and added recovery when a late audio reset disables WebRTC audio after CallKit activation, preventing silent calls during cold-start and push-answer races ([#403](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/403)).
- **Push INVITE Timeout Cleanup**: Start the push INVITE watchdog after registration and `attachCalls`, ensuring passive secondary devices stop ringing when an INVITE is not replayed while preserving normal answer, decline, disconnect, and cleanup paths ([#383](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/383)).
- **Default ICE Server Configuration**: Removed the secondary `turns:turn2.telnyx.com:443` endpoint from the default production ICE server list; the primary TURNS endpoint and other STUN/TURN defaults remain unchanged ([#405](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/405)).

### Testing
- **TURN Configuration Coverage**: Enabled the existing TURN configuration suite in the Xcode test target and added coverage confirming that custom ICE catalogs replace, rather than append to, the default Telnyx servers ([#400](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/400)).

## [4.2.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.2.0) (2026-08-25)

### Enhancements
- **WebRTC 150**: Upgraded the CocoaPods and Swift Package Manager WebRTC dependencies to 150.0.0 ([#391](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/391)).
- **Call Report Diagnostics**: Expanded call reports with native codec, media-source, transport, selected ICE-pair, gathered-candidate, and ICE lifecycle data; report logs now redact ICE credentials ([#385](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/385), [#389](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/389)).
- **Reliable Call Report Uploads**: Added periodic flushing, chunking for oversized reports, and persistent retry for failed uploads.
- **Media Recovery**: Added inbound-media health monitoring, ICE restart verification, and relay-only fallback for failed direct VPN media paths ([#379](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/379), [#380](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/380), [#381](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/381), [#384](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/384)).

### Bug Fixes
- **Push Reconnect Voice SDK ID**: Prefer the fresh `voice_sdk_id` supplied in VoIP push metadata when reconnecting, preventing reconnects from using a stale cached ID ([#386](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/386)).

## [4.1.2](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.1.2) (2026-07-21)

### Bug Fixes
- **Regional VoIP Push Connections**: Preserve the configured signaling region when rebuilding the server configuration from a VoIP push, ensuring push-triggered connections remain pinned to the selected regional endpoint.

### Enhancements
- **Regional Signaling Diagnostics**: Log the resolved signaling server URL whenever a non-auto region is configured.

## [4.1.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.1.1) (2026-07-19)

### Bug Fixes
- **Push Call ID Mapping**: Preserved the call ID supplied in push metadata for app-facing callbacks while using the signaling socket call ID internally. This fixes push-originated call handling, including calls received while another call is active ([#365](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/365), [#368](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/368), [#369](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/369)).

### Enhancements
- **Late Push Fanout**: Enabled late push fanout when `pushWhenActive` is configured, improving delivery behavior for calls received while the app is active ([#367](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/367)).

## [4.1.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.1.0) (2026-07-15)

### Bug Fixes
- **Audio Route Observer Persistence**: `TxClient.disconnect()` no longer removes the `AVAudioSession.routeChangeNotification` observer. The observer was previously removed on every disconnect but never re-registered on subsequent `connect()` calls, which silently broke speaker and audio-route tracking after a single disconnect/reconnect cycle. Observer cleanup is now exclusively handled in `deinit`, matching the existing behavior of the `acmResetStarted` / `acmResetCompleted` observers (VSDK-337 / IOS-C26).
- **Socket Connection Timeout / Redial**: The signaling socket now always arms a 5s connection-timeout watchdog and redials on a stalled handshake, instead of only doing so when a region fallback was possible. Previously, on the default `wss://rtc.telnyx.com` URL the watchdog never started (the host has no valid region prefix) and the underlying request timeout was overridden to 120s, so a lost SYN after a VoIP push left the dial hanging on TCP retransmit backoff with no recovery — causing answer-from-push failures on cold start. On timeout the socket now falls back to the auto region only for genuine Telnyx regional hosts (`*.rtc.telnyx.com` / `*.rtcdev.telnyx.com`) and otherwise redials the same server, the duplicate disconnect callback from the timed-out socket is suppressed so it does not surface a spurious disconnect mid-redial, and the push socket-only reconnect path no longer force-unwraps a possibly-nil `TxConfig` ([#348](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/348)).
- **Call Quality NaN / Band Gaps**: `MOSCalculator.calculateMOS(jitter:rtt:packetsReceived:packetsLost:)` now returns `Double.nan` when the inputs are non-finite or the R-factor → MOS math overflows, instead of clamping to `1.0` (which mapped to `.bad`) or letting the host app see `NaN`. `MOSCalculator.getQuality(mos:)` treats `NaN` and `±infinity` as `.unknown` and uses continuous thresholds (`> 4.2`, `>= 4.1`, `>= 3.7`, `>= 3.1`, else `.bad`) so values like `4.05` and `3.65` are no longer mis-rated as `.bad` ([VSDK-338](https://linear.app/telnyx/issue/VSDK-338)).

## [4.0.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.0.1) (2026-05-25)

### Bug Fixes
- **Push Reattach Trickle ICE**: Fixed push notification reattach flow so it respects the configured `useTrickleIce` setting when reconnecting from a VoIP push ([#343](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/343)).
- **Push Answer Login Race**: Fixed duplicate push login handling by waiting for the CallKit answer path before sending push login, improving reliability when answering incoming VoIP push calls ([#345](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/345)).

## [4.0.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/4.0.0) (2026-05-05)

### ⚠️ Breaking Changes

**Native iOS missed call notifications are now opt-in**

Starting in v4.0.0, native iOS clients no longer advertise missed call notification support by default. To enable missed call notifications, set `enableMissedCallNotifications: true` in `TxConfig`.

**Action Required:** If your app relies on native iOS missed call VoIP push notifications, update your SDK configuration to explicitly opt in before upgrading. See the migration guide for migrating from v3 to v4.

### Features
- **Missed Call Notification Opt-In**: Added `enableMissedCallNotifications` to `TxConfig` so native iOS apps can explicitly opt in to missed call VoIP push notifications when needed.

### Bug Fixes
- **Push Notification Safety**: Improved VoIP push notification handling by removing unsafe UUID processing during push-driven call setup.

## [3.2.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/3.2.1) (2026-04-15)

### Bug Fixes
- **Push Notification Socket Stability**: Fixed 401 error corruption when receiving VoIP push notifications. The SDK no longer replies to `telnyx_rtc.ping` on unauthenticated push sockets, preventing server 401 responses that corrupt SDK state and block all future calls ([#337](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/337))

## [3.2.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/3.2.0) (2026-03-06)

### Features
- **Automatic Call Quality Reporting**: Implemented automatic collection and reporting of WebRTC statistics and call lifecycle events. The SDK now collects audio quality metrics (MOS, jitter, packet loss, RTT), connection stats, and structured debug logs during calls, then automatically posts comprehensive call reports to voice-sdk-proxy at call end for troubleshooting and quality analysis. Configurable via `TxConfig` with options for collection interval, log level filtering, and buffer limits. Enabled by default ([#325](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/325))

## [3.1.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/3.1.0) (2026-02-26)

### Bug Fixes
- **Call Reject Handling**: Fixed causeCode in bye message when rejecting incoming calls. Calls rejected in NEW state now properly send causeCode 17 (USER_BUSY) instead of 16 (NORMAL_CLEARING), preventing the backend from retrying call delivery indefinitely ([#327](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/327))

### Features
- **TURN Server Configuration**: Ported TURN server improvements from JS SDK for cross-platform consistency. Added UDP TURN servers as primary transport for lower latency, with TCP TURN servers as fallback for restrictive firewalls. Added Google STUN server (stun.l.google.com:19302) for redundancy. ICE server connection order: STUN → TURN UDP → TURN TCP ([#326](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/326))

## [3.0.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/3.0.0) (2026-02-03)

### ⚠️ Breaking Changes

**Missed Call Notification Handling Required**

Starting in v3.0.0, you **must** handle missed call VoIP push notifications in your app. Failure to properly handle these notifications can lead to Apple disabling VoIP push notification delivery to your app, breaking incoming call functionality.

**Action Required:** Implement the missed call notification handler as described in the migration guide (`docs-markdown/migrations/v2-to-v3.md`) before upgrading to v3.0.0.

### Features
- **Trickle ICE Support**: Added support for Trickle ICE to improve connection establishment time and reliability. Enable by setting `useTrickleIce: true` in `TxConfig`. Candidates are sent immediately as discovered, reducing call setup latency ([#291](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/291))
- **Push Notification Call Decline**: Implemented proper call decline flow via push notifications. Calls can now be immediately rejected without waiting for full SDK connection, eliminating race conditions when CallKit notifications appear before SDK is ready. **Backward compatible** - no changes required in app implementation ([#236](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/236))
- **Missed Call Handling**: Added server-side support for missed call VoIP push notifications sent to iOS SDK v3.0.0+ clients. When a call is rejected remotely, Telnyx servers send a "Missed call!" push notification allowing your app to automatically dismiss the CallKit UI, preventing users from accepting stale notifications. **Implementation required** - See migration guide for handler implementation ([#254](https://github.com/team-telnyx/telnyx-webrtc-ios/pull/254))

## [2.4.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.4.0) (2025-11-17)

### Features
- **AI Agent Image Support**: Added ability to send Base64 encoded images to AI assistants during conversations through `sendAIAssistantMessage()` method with multi-image support

## [2.3.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.3.1) (2025-10-27)

### Bug Fixes
- Fixed speaker state preservation during network reconnection and manual ACM (AudioDeviceModule) reset to prevent speakerphone from deactivating when switching networks

## [2.3.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.3.0) (2025-10-21)

### Features
- **Preferred Audio Codecs**: Added support for preferred audio codec selection
  - `TxClient.getSupportedAudioCodecs()`: Query supported audio codecs available for calls
  - `Call.setPreferredCodecs()`: Set preferred audio codecs for individual calls

## [2.2.2](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.2.2) (2025-10-08)

### Features
- **Anonymous Login for AI-Agent**: Added support for anonymous authentication specifically designed for AI-Agent integration, allowing connections without traditional credentials

### Bug Fixes
- Fixed speaker restoration after ACM (AudioDeviceModule) buffer reset to maintain the previously selected audio route
- Fixed User-Agent header formatting and content

## [2.2.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.2.1) (2025-09-23)

### Bug Fixes
- Improve audio connection performance by removing unnecessary audio device resets during mute/unmute operations
- Maintain audio route change subscriptions throughout the client lifecycle instead of unsubscribing on disconnect

## [2.2.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.2.0) (2025-09-19)

### Features
- **ICE Renegotiation**: Enhanced ICE candidate renegotiation process to improve call quality during network fluctuations
- **ACM Buffer Reset**: Implemented automatic AudioDeviceModule (ACM) buffer reset mechanism based on RTT monitoring to reduce audio delay. The ACM buffer is automatically reset when RTT exceeds 1000ms. Requires `debug: true` and `enableQualityMetrics: true` flags in `TxConfig` to enable RTT monitoring and automatic buffer reset functionality
- **WebRTC Stats Control**: Added new `sendWebRTCStatsViaSocket` flag in `TxConfig` to control whether WebRTC statistics are sent via socket to Telnyx servers

## [2.1.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.1.0) (2025-07-31)

### Features
- SDK Region Selection

### Enhancements
- Improved reconnection logic for thread safety

## [2.0.2](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.0.2) (2025-05-26)

### Bug Fixes
- Improved call quality metrics for real-time monitoring of call quality metrics
- Fix cause codes for reject and normal clearing

## [2.0.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.0.1) (2025-05-26)

### Bug Fixes
- Fixed initialization of `reconnectTimeOut` parameter in `TxConfig` that was not being properly assigned during configuration

## [2.0.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/2.0.0) (2025-05-21)

### Features
- WEBRTC-2686: Expose Call Termination Reasons in SDK and Surface Error Messages

### Fixes
- Fix Ringback Tone for parked calls


## [1.2.3](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.2.3) (2025-05-02)

### Enhancements
- Implemented CallQuality metrics for real-time monitoring of call quality metrics including:
  - Jitter measurements
  - Packet loss statistics
  - Latency tracking
  - MOS (Mean Opinion Score) estimation
  
## [1.2.2](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.2.2) (2025-03-20)

### Enhancements
- Improved call reconnection process for better reliability during network changes
- Added configurable reconnection timeout for more control over network recovery

## [1.2.1](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.2.1) (2025-03-11)

### Bug Fixes
- Disabled WebRTC stats during socket reconnection process to improve call reconnection speed.

## [1.2.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.2.0) (2025-03-01)

### Enhacement
- **Custom Logs Support**: 
  - Added support for custom logs in the SDK. You can now pass a customLogger in TxConfig to handle SDK logs.
  - If no custom logger is provided, logs will be printed to the console based on the configured logLevel (.none by default).

### Reconnection Enhancements
- Improved call reconnection handling when switching networks (Wi-Fi / mobile data).
- New CallState: Introduced a new DROPPED state to better track when a call is lost due to network issues.

```Swift
/// `CallState` represents the state of the call
public enum CallState: Equatable {
    /// New call has been created in the client.
    case NEW
    /// The outbound call is being sent to the server.
    case CONNECTING
    /// Call is pending to be answered. Someone is attempting to call you.
    case RINGING
    /// Call is active when two clients are fully connected.
    case ACTIVE
    /// Call has been held.
    case HELD
    /// Call has ended.
    case DONE
    /// The active call is being recovered. Usually after a network switch or bad network
    case RECONNECTING(reason: Reason)
    /// The active call is dropped. Usually when the network is lost.
    case DROPPED(reason: Reason)

    /// Enum to represent reasons for reconnection or call drop.
    public enum Reason: String {
        case networkSwitch = "Network switched"
        case networkLost = "Network lost"
        case serverError = "Server error"
    }

    /// Helper function to get the reason for the state (if applicable).
    public func getReason() -> String? {
        switch self {
        case let .RECONNECTING(reason), let .DROPPED(reason):
            return reason.rawValue
        default:
            return nil
        }
    }
}

```

## [1.1.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.1.0) (2025-02-17)

### Bug Fixes
- Fix callstate sequence for outgoing and incoming calls
- Fix network switch for foreground calls

## [1.0.0](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/1.0.0) (2025-02-11)

### Enhacement
- Added forceRelayCandidate configuration:
    - Allows control over local network access on iOS.
    - When set to true, the connection will only use TURN servers, preventing local network candidate gathering and avoiding the permission popup.

- Enabled SDK support for simulators on Mac with M-series chips: Improved compatibility to allow testing the SDK on Apple Silicon simulators.

## [0.1.42](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.42) (2025-02-04)

### Bug Fixes
- Removed Bugsnag dependency

## [0.1.41](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.41) (2025-01-27)

### Bug Fixes
- Improved the CallKit speaker button behavior to ensure consistent functionality. The button now accurately reflects the current audio output state. Adjustments were made to the RTCAudioSession handling to resolve the issue.

## [0.1.40](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.40) (2025-01-22)

### Bug Fixes
- Fix build on SPM: Added Foundation imports.

## [0.1.39](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.39) (2025-01-10)

### Enhacement
- Enable/Disable WebRTC Statistics: You can now toggle WebRTC Statistics. When enabled, all WebRTC stats are uploaded to our servers. These statistics can be accessed via the Telnyx Portal under the Object Storage section associated with the account used to generate the credentials for the SDK login.


## [0.1.38](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.38) (2024-11-13)

### Bug Fixes
- Prevent adding ICE candidates after negotiation ends or connection is established


## [0.1.37](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.37) (2024-10-29)

### Bug Fixes

- Enhanced WebSocket and RTC peer reconnection logic to ensure seamless recovery during network disconnections or switches.


## [0.1.36](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.36) (2024-10-17)

### Bug Fixes

- Resolved a race condition affecting the handling of early "Bye" messages.


## [0.1.35](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.35) (2024-09-19)

### Bug Fixes

- Privacy Manifest improvements


## [0.1.34](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.34) (2024-09-04)

### Enhancement

- WebRTC Debug Report: upload debug data.

### Bug Fixes

- Reconnect when network disconnect
- Generic Client Error Fix for Attach Call Method : If attach_call call fails the sdk invokes the remoteCallEnded(..) method to identify and end the call



## [0.1.33](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.33) (2024-08-28)

### Enhancement

- WebRTC Debug Report: added timestamp and data type.


## [0.1.31](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.31) (2024-07-24)

### Feature

- WebRTC Debug Report: Collect debug statistics


## [0.1.30](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.30) (2024-07-24)

### Bug Fixing

- Fix Package.Swift file to support Swift Package Manager.


## [0.1.29](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.29) (2024-06-26)

### Bug Fixing

- Updated sdpSemantics to use `unifiedPlan`
- Fix WebRTC Audio Session


## [0.1.28](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.28) (2024-05-14)

### Bug Fixing

- Privacy Manifest improvements


## [0.1.28](https://github.com/team-telnyx/telnyx-webrtc-ios/releases/tag/0.1.27) (2024-05-09)

### Bug Fixing

- Added Privacy Manifest
