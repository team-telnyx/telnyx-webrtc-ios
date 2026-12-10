# Cellular radio change recovery

The SDK detects changes in the **data subscription's reported radio access technology**, even when NetworkMonitor continues to classify the path as cellular. During an established call, a radio-technology or active data-subscription change notifies the signaling health monitor and invokes the existing `reconnectClient()` path, just like a Wi-Fi/cellular path change. This closes the recovery-trigger gap for cellular transitions that do not produce a coarse network-state change.

## Recovery behavior

- `radioTechnologyChanged` and `dataServiceChanged` trigger recovery for active or held calls while cellular monitoring remains eligible.
- Initial `baseline`, `unavailable`, and repeated identical observations do not trigger recovery.
- Events queued before monitoring stops or before the path leaves cellular are ignored for recovery, including after monitoring restarts or cellular connectivity returns.
- If a call is already reconnecting, additional radio events do not start another reconnect.
- Recovery uses the existing reconnect configuration, disconnect/reattach handling and timeouts. Radio observation does not introduce a separate unconditional ICE restart or change the existing three-second peer-disconnection fallback delay.
- No established call means no radio-triggered reconnect.

## Logs and call reports

SDK logs use the `[CELLULAR-RADIO]` prefix. When call reporting is enabled with info-level logs, the same observation context is attached to each current call as `Cellular radio observed`. Observation logging alone does not mean recovery ran; check the existing reconnect and call-state logs too.

Each event contains:

- `observedAt`: UTC observation time, including fractional seconds.
- `kind`: `baseline`, `radioTechnologyChanged`, `dataServiceChanged`, or `unavailable`.
- `previousRadioTechnology` and `radioTechnology`: `NR`, `NRNSA`, `LTE`, `3G`, `2G`, `other`, or `unavailable`.

`baseline` establishes the current observation; it is not a handover. A change of data subscription is labelled separately from a radio-technology change. Missing data resets the baseline rather than creating a transition across a gap. Repeated identical observations are suppressed. No subscription identifiers, carrier details, addresses, or cell identifiers are written to these events.

## How it works and its limits

Each client's NetworkMonitor owns its own CoreTelephony observer. It samples the active data subscription on cellular path callbacks, service radio-access-technology notifications, and data-service delegate callbacks. Monitoring does not depend on the signaling hostname, certificate policy, or a local proxy.

A satisfied cellular path is required; Wi-Fi or connectivity loss clears the baseline. Radio notifications can trigger recovery without another NWPath callback. However, eligibility reflects the **last observed path**, not proof of the media route at that instant. A radio-technology change does not necessarily mean the IP address changed or the media connection failed; reconnecting can itself briefly interrupt otherwise healthy audio.

An `NR` → `NRNSA` observation can indicate a reported SA → NSA transition. Selecting the active data subscription requires iOS 13; older runtimes report `unavailable` rather than guessing between subscriptions. NR/NRNSA values require iOS 14.1. Public CoreTelephony APIs do not guarantee notifications for every radio handover. Same-technology cell changes are not detectable here, and callbacks may be delayed or coalesced. Missing callbacks or unavailable radio information must not be interpreted as stable connectivity. Simulator tests exercise injected observations, not real cellular hardware.

## ICE restart media-path diagnostics

When info-level call reporting is enabled, the existing ICE restart flow adds
`ICE restart media-path observation` and `ICE restart RTP counter snapshot` log
entries before restart and after the remote answer is applied. Entries share a
per-call `restartAttemptId` and distinguish `beforeRestart` from
`remoteSDPApplied`. This does not start an ICE restart on every radio event or
change recovery timing.

The observations compare complete local/remote ICE ufrag sets, including multiple
media sections and punctuation. They report availability and change booleans,
not raw ufrags, SDP or ICE passwords. Missing values are unknown, not a confirmed
change. Stats include report-local sample IDs, timestamps and allowlisted numeric
RTP/transport counters; candidate addresses and TURN credentials are excluded.
Snapshots are asynchronous, so correlate by attempt and phase rather than log
arrival order. No new debug-report wire schema or public notification is added.

These hooks run only if the existing recovery path actually performs an ICE
restart. A reconnect/reattach that does not invoke that flow will not produce
these entries. Applying an answer, changed ufrags and a single counter snapshot
are **not proof of restored bidirectional audio**. Use ongoing call-report stats
and physical-device verification to establish sustained media flow.

## Device validation

1. Enable SDK logs and info-level call reports. Record a stable-cellular control call and check that baseline/unchanged observations do not reconnect it.
2. Reproduce the reported transition on the affected carrier/device while the network remains cellular. Verify a change event invokes the existing reconnect path, then check reattachment and restored bidirectional audio/RTP.
3. Exercise repeated notifications and a second transition during reconnect; verify no duplicate recovery starts.
4. Exercise Wi-Fi ↔ cellular, connectivity loss/return, dual-SIM data switching, held calls, and monitoring stop/restart. Verify baseline resets and queued stale events do not reconnect a later path.
5. Obtain phone-facing gateway captures separately if needed. The SDK does not capture RTP packets or prove b2bua-rtc behavior when the ICE ufrag changes.

This adds a cellular-change recovery trigger, not a guarantee that every handover will be detected or that the reported audio interruption is resolved. Physical-device/carrier validation is still required. It does not address an unrelated microphone-capture failure on a stable Wi-Fi connection.
