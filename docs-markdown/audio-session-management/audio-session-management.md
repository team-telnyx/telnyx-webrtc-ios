# App-Managed Audio Session

The Telnyx iOS WebRTC SDK can leave the shared audio session (`AVAudioSession`) entirely to the host app. This is useful when the app drives its own `CXProvider` and applies its own audio-session configuration, so the SDK does not reconfigure or activate the session underneath it.

## Overview

By default (SDK-managed mode) the SDK configures the audio session for calls and runs audio recovery activation cycles. Apps that own the audio session themselves can opt out with `audioSessionManagement: .appManaged` on `TxConfig`. No source patches are required; the opt-out ships in the SDK.

The option is supported on both authentication paths (SIP credentials and token) and defaults to the previous SDK-managed behaviour, so existing apps keep working unchanged.

## Usage

Choose the value when creating `TxConfig`, before `connect()`:

```swift
let txConfig = TxConfig(
    token: "MY_JWT_TELNYX_TOKEN",
    pushDeviceToken: "DEVICE_APNS_TOKEN",
    logLevel: .all,
    audioSessionManagement: .appManaged
)

try telnyxClient.connect(txConfig: txConfig)
```

`TxConfig.audioSessionManagement` accepts `AudioSessionManagement`:

- `.sdkManaged` (default) keeps the SDK-managed behaviour of previous releases.
- `.appManaged` makes the app own the audio session. The SDK performs no automatic session category, mode, options, buffer or activation writes at call setup or during audio recovery, and does not force WebRTC manual-audio mode.

## What the SDK still does in app-managed mode

Signaling, ICE recovery and unrelated media functionality are unchanged. Only the automatic audio-session configuration and activation cycles are skipped:

- The WebRTC track-level audio-device reset (the mute/unmute sequence that clears accumulated audio buffers) still runs, so media recovery keeps working. `call.resetAudioDevice()` remains available if you want to run it explicitly.
- SDK-provided ringtones and ringback tones still play, but the SDK does not configure or activate the session for them. Keep the session active while a call rings if you rely on SDK-provided tones.

## Host responsibilities in app-managed mode

The app owns the audio session and must:

- Configure and activate the `AVAudioSession` (category, mode, options, activation and deactivation) — typically from your `CXProvider` `provider(_:didActivate:)` / `provider(_:didDeactivate:)` callbacks.
- Select the audio route (earpiece, speaker, Bluetooth) — `TxClient.setSpeaker()` and `TxClient.setEarpiece()` remain app-invoked overrides on the active session.
- Forward CallKit activation through `TxClient.enableAudioSession(audioSession:)` and deactivation through `TxClient.disableAudioSession(audioSession:)` (or set `TxClient.isAudioDeviceEnabled`).

## Initialization timing and shared ownership

- The policy is read when `TxConfig` is created and copied to each `Call` and `Peer` when the call is created. Calls created while the policy is `.appManaged` leave the audio session untouched; calls created before keep the policy they were created with.
- `RTCAudioSession` is a process-wide shared object. Each client carries its own policy, so apps that mix SDK-managed and app-managed clients in the same process should configure the shared session for whichever client currently owns it, rather than relying on the SDK to reconcile the two.
- The global WebRTC audio-session default that `TxClient` applies at initialization (`RTCAudioSessionConfiguration.setWebRTC`) is unchanged: it only carries the SDK's call category options, which WebRTC may reapply when it configures the session itself. If your app fully owns the session, replace that global configuration with your own after creating the client.

## App-invoked helpers

These helpers remain app-invoked in both modes and behave identically:

- `TxClient.enableAudioSession(audioSession:)` / `TxClient.disableAudioSession(audioSession:)`: forward the CallKit activation state to the WebRTC audio session, set the WebRTC audio-enabled flag, apply the WebRTC call audio-session configuration (category, mode and category options) on activation, and reset the SDK call category on deactivation. Call them only from your CallKit provider callbacks.
- `TxClient.setSpeaker()` / `TxClient.setEarpiece()`: explicit route overrides.

## Related Documentation

- [TxClient Configuration](../extensions/TxClient.md)
- [Call Management](../extensions/Call.md)
