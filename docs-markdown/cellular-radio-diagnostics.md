# Cellular radio diagnostics

The SDK records changes in the **data subscription's reported radio access technology**, even when NetworkMonitor continues to classify the path as cellular. This is diagnostic evidence only: it does not trigger ICE restart, disconnect/reattach, or change the existing three-second peer-disconnection recovery delay.

## Where to look

SDK logs use the `[CELLULAR-RADIO]` prefix. When call reporting is enabled with info-level logs, the same context is attached to each current call as `Cellular radio observed`.

Each event contains:

- `observedAt`: UTC observation time, including fractional seconds.
- `kind`: `baseline`, `radioTechnologyChanged`, `dataServiceChanged`, or `unavailable`.
- `previousRadioTechnology` and `radioTechnology`: `NR`, `NRNSA`, `LTE`, `3G`, `2G`, `other`, or `unavailable`.

`baseline` establishes the current observation; it is not a handover. A change of data subscription is labelled separately from a radio-technology change. Unknown or missing data resets the baseline rather than creating a transition across a gap. Repeated identical observations are suppressed. No subscription identifiers, carrier details, addresses, or cell identifiers are written to these events.

## How it works and its limits

Each client's NetworkMonitor owns its own CoreTelephony observer. It samples the active data subscription on cellular path callbacks, service radio-access-technology notifications, and data-service delegate callbacks. Monitoring does not depend on the signaling hostname, certificate policy, or a local proxy.

A satisfied cellular path is required; Wi-Fi or connectivity loss clears the baseline. Radio notifications can therefore produce diagnostics without another NWPath callback. However, this reflects the **last observed path**, not proof of the media route at that instant.

An `NR` → `NRNSA` observation is useful evidence for a reported SA → NSA transition. Selecting the active data subscription requires iOS 13; older runtimes report `unavailable` rather than guessing between subscriptions. NR/NRNSA values require iOS 14.1. Public CoreTelephony APIs do not guarantee notifications for every radio handover. Same-technology cell changes are not detectable here, and callbacks may be delayed or coalesced. Missing callbacks or unavailable radio information must not be interpreted as stable connectivity. Simulator tests exercise injected observations, not real cellular hardware.

## Device validation

1. Enable SDK logs and info-level call reports. Record a stable-cellular control call.
2. Reproduce the reported transition on the affected carrier/device and check for a radio event while the network remains cellular.
3. Correlate its observation time with peer disconnection, existing recovery logs, ICE offer/answer, and client outbound/inbound RTP counters.
4. Exercise Wi-Fi ↔ cellular, connectivity loss/return, and dual-SIM data switching. Verify baseline reset and distinct data-service events.
5. Obtain phone-facing gateway captures separately if needed. The SDK does not capture RTP packets or prove b2bua-rtc behavior when the ICE ufrag changes.

This instrumentation does not establish a fix for the reported 7–19-second audio interruption. Recovery-policy changes require a separately validated follow-up.
