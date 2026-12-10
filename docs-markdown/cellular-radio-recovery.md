# Cellular radio change recovery

The SDK detects changes in the **data subscription's reported radio access technology**, even when NetworkMonitor continues to classify the path as cellular. During an established call these changes feed the existing signaling health monitor, closing the recovery-trigger gap for cellular transitions that do not produce a coarse network-state change.

The two kinds of change are handled differently, because they affect the connection differently.

## Recovery behavior

### Data subscription change (`dataServiceChanged`)

On a dual-SIM device, switching the line that carries mobile data (manually, or automatically through iOS cellular data switching) moves the call to a different carrier connection with a different IP address. The signaling socket cannot survive that, so this uses the existing `reconnectClient()` reconnect/reattach path, like a Wi-Fi/cellular path change. It applies to active and held calls.

### Radio technology change (`radioTechnologyChanged`)

A radio technology change (for example LTE ↔ 5G NSA, or 3G → LTE) often keeps the same IP address, socket and media path; on 5G NSA networks it can flap while moving without any connectivity change. It is therefore a **low-confidence hint**, as browser `online`/`offline` events are in the JS SDK: it accelerates a signaling health check but never starts recovery on its own.

1. The signaling health monitor sends a `telnyx_rtc.ping` probe.
2. No matching response within 5 seconds (or no socket to send it on): reconnect/reattach.
3. Probe answered: for an active call, inbound RTP is sampled every second for up to 10 seconds.
   - Packets keep arriving: no recovery. The call is not interrupted.
   - No new inbound packets for 2 seconds: ICE restart, then the existing post-restart media verification, then reconnect/reattach if media still has not resumed.
   - No RTP samples at all (call reports disabled): no recovery; there is no evidence of a stall.
4. Held calls have no media to watch: the probe alone decides (answered: nothing; unanswered: reconnect/reattach).

A real peer-connection or ICE failure during the watch window escalates immediately rather than waiting for the window to end. A failure (or a sustained peer disconnection) that arrives while the probe is still pending is held rather than dropped: once the probe is answered it starts an ICE restart, and if the probe times out the reattach covers it. A held disconnection is dropped if the peer reconnects before the probe is answered, so a healed call is not restarted; a held peer or ICE failure is kept. This applies to every signaling probe, including the periodic health check. Outside this window the monitor's steady-state behavior is unchanged: a quiet inbound stream alone does not trigger recovery.

### Common rules

- Initial `baseline`, `unavailable`, and repeated identical observations do not trigger recovery.
- Events queued before monitoring stops or before the path leaves cellular are ignored for recovery, including after monitoring restarts or cellular connectivity returns.
- If recovery is already in progress (probing, ICE restart, verification or reconnecting), further radio events are ignored.
- Ringing calls, or no established call, mean no radio-triggered recovery.
- Recovery uses the existing reconnect configuration, reattach handling, ICE restart timeout and post-restart media verification. The three-second peer-disconnection fallback is unchanged.

## Logs and call reports

SDK logs use the `[CELLULAR-RADIO]` prefix. When call reporting is enabled with info-level logs, the same observation context is attached to each current call as `Cellular radio observed`. Observation logging alone does not mean recovery ran; check the existing reconnect and call-state logs too.

Each event contains:

- `observedAt`: UTC observation time, including fractional seconds.
- `kind`: `baseline`, `radioTechnologyChanged`, `dataServiceChanged`, or `unavailable`.
- `previousRadioTechnology` and `radioTechnology`: `NR`, `NRNSA`, `LTE`, `3G`, `2G`, `other`, or `unavailable`.

`baseline` establishes the current observation; it is not a handover. A change of data subscription is labelled separately from a radio-technology change. Missing data resets the baseline rather than creating a transition across a gap. Repeated identical observations are suppressed. No subscription identifiers, carrier details, addresses, or cell identifiers are written to these events.

## How it works and its limits

Each client's NetworkMonitor owns its own CoreTelephony observer. It samples the active data subscription on cellular path callbacks, service radio-access-technology notifications, and data-service delegate callbacks. Monitoring does not depend on the signaling hostname, certificate policy, or a local proxy.

A satisfied cellular path is required; Wi-Fi or connectivity loss clears the baseline. Radio notifications can trigger a signaling probe or reconnect without another NWPath callback. However, eligibility reflects the **last observed path**, not proof of the media route at that instant. A radio-technology change does not necessarily mean the IP address changed or the media connection failed, which is why it is verified with a probe and inbound RTP before any recovery: reconnecting can itself briefly interrupt otherwise healthy audio. Inbound packet counts show whether media is arriving, not whether the far end receives our audio, and a stall shorter than the stall threshold or starting near the end of the watch window is left to the regular peer-connection recovery.

An `NR` → `NRNSA` observation can indicate a reported SA → NSA transition. Selecting the active data subscription requires iOS 13; older runtimes report `unavailable` rather than guessing between subscriptions. NR/NRNSA values require iOS 14.1. Public CoreTelephony APIs do not guarantee notifications for every radio handover. Same-technology cell changes are not detectable here, and callbacks may be delayed or coalesced. Missing callbacks or unavailable radio information must not be interpreted as stable connectivity. Simulator tests exercise injected observations, not real cellular hardware.

## ICE restart media-path diagnostics

When info-level call reporting is enabled, the existing ICE restart flow adds
`ICE restart media-path observation` and `ICE restart RTP counter snapshot` log
entries before restart and after the remote answer is applied. Entries share a
per-call `restartAttemptId` and distinguish `beforeRestart` from
`remoteSDPApplied`. The diagnostics themselves never start an ICE restart or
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
2. Reproduce the reported transition on the affected carrier/device while the network remains cellular. During a call, switching Settings → Cellular → Voice & Data between LTE and 5G produces a `radioTechnologyChanged` event on demand. Check the `[CALL-RECOVERY]` logs: a probe, then either "no recovery needed" with uninterrupted audio, or an ICE restart (or reattach) followed by restored bidirectional audio/RTP.
3. Exercise repeated notifications and a second transition during recovery; verify no duplicate recovery starts. On a 5G NSA network, keep a call up while moving and confirm ordinary LTE ↔ NRNSA changes do not interrupt it.
4. Exercise Wi-Fi ↔ cellular, connectivity loss/return, dual-SIM data switching, held calls, and monitoring stop/restart. Verify baseline resets and queued stale events do not reconnect a later path.
5. Obtain phone-facing gateway captures separately if needed. The SDK does not capture RTP packets or prove b2bua-rtc behavior when the ICE ufrag changes.

This adds cellular-change recovery triggers, not a guarantee that every handover will be detected or that the reported audio interruption is resolved. Physical-device/carrier validation is still required. It does not address an unrelated microphone-capture failure on a stable Wi-Fi connection.
