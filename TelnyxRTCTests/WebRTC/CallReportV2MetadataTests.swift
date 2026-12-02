//
//  CallReportV2MetadataTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import WebRTC
@testable import TelnyxRTC

/// Tiny deterministic Bundle fixture: `NativeV2StartupFacts.read(bundle:...)` consults
/// only `infoDictionary` and `bundleIdentifier`, so a Bundle subclass carrying the
/// fixture dictionary (nil stays nil; an explicit empty dictionary stays non-nil) and a
/// nil identifier is fully self-contained, with no file-system or app-bundle dependence.
private final class StartupFixtureBundle: Bundle {
    private let fixtureDictionary: [String: String]?

    init(fixtureDictionary: [String: String]?) {
        self.fixtureDictionary = fixtureDictionary
        super.init()
    }

    override var infoDictionary: [String: Any]? {
        get {
            guard let fixtureDictionary = fixtureDictionary else { return nil }
            return fixtureDictionary as [String: Any]
        }
    }

    override var bundleIdentifier: String? { nil }
}

/// Focused regressions for the t031 bounded metadata parity slice:
/// startup provenance allowlist/omission semantics, the bounded call-owned playout
/// observation (change-dedup plus a hard cap that survives peer replacement),
/// audio-route fact retention through every full media snapshot, inventory
/// availability semantics (unknown vs measured-empty), tcp_type ICE field mapping,
/// and the effective ICE server count that flows into Call/Peer and the V2
/// `ice_servers_count`.
final class CallReportV2MetadataTests: XCTestCase {

    // MARK: - Startup provenance facts

    private func makeFacts(info: [String: String]? = ["CFBundleShortVersionString": "1.2.3",
                                                      "CFBundleVersion": "42"],
                           simulator: Bool = false,
                           machine: String) -> NativeV2StartupFacts {
        let bundle = StartupFixtureBundle(fixtureDictionary: info)
        return NativeV2StartupFacts.read(
            bundle: bundle,
            sdkVersion: "4.2.3",
            debugBuild: false,
            simulator: simulator,
            machine: machine)
    }

    func testStartupFactsAllowlistOnly() throws {
        let json = makeFacts(machine: "iPhone15,3").toJson()
        XCTAssertEqual(Set(json.keys), Set(["startup"]), "only the startup namespace is emitted")
        let startup = try XCTUnwrap(json["startup"] as? [String: Any])
        XCTAssertEqual(Set(startup.keys), Set(["device", "os", "app", "sdk"]))
        let device = try XCTUnwrap(startup["device"] as? [String: Any])
        XCTAssertEqual(device["manufacturer"] as? String, "Apple")
        XCTAssertEqual(device["model"] as? String, "iPhone15,3")
        let os = try XCTUnwrap(startup["os"] as? [String: Any])
        XCTAssertEqual(Set(os.keys), Set(["version"]))
        let app = try XCTUnwrap(startup["app"] as? [String: Any])
        XCTAssertEqual(Set(app.keys), Set(["version_name", "version_build"]))
        let sdk = try XCTUnwrap(startup["sdk"] as? [String: Any])
        XCTAssertEqual(Set(sdk.keys), Set(["version", "build_debug"]))
        XCTAssertFalse(startup.keys.contains("serial"), "no device serial is emitted")
        XCTAssertFalse(startup.keys.contains("udid"), "no UDID is emitted")
        XCTAssertFalse(startup.keys.contains("user_device_name"), "no user device name is emitted")
    }

    func testStartupFactsSimulatorNeverBecomesDeviceModel() {
        for pseudo in ["arm64", "x86_64"] {
            let facts = makeFacts(simulator: true, machine: pseudo)
            XCTAssertNil(facts.model, "a simulator pseudo-identifier must not become a device model")
            XCTAssertTrue(facts.simulator)
            let startup = facts.toJson()["startup"] as? [String: Any]
            let device = startup?["device"] as? [String: Any]
            XCTAssertEqual(device?["simulator"] as? Bool, true)
            XCTAssertNil(device?["model"])
        }
    }

    func testStartupFactsGenuineHardwareModelOnly() {
        for machine in ["iPhone15,3", "iPad13,4", "Mac15,6"] {
            let facts = makeFacts(simulator: false, machine: machine)
            XCTAssertEqual(facts.model, machine)
            XCTAssertFalse(facts.simulator)
            let device = (facts.toJson()["startup"] as? [String: Any])?["device"] as? [String: Any]
            XCTAssertFalse(device?.keys.contains("simulator") ?? true)
        }
        for machine in ["arm64", "x86_64", "Unsupported", ""] {
            let facts = makeFacts(simulator: false, machine: machine)
            XCTAssertNil(facts.model, "a non-Apple-product identifier stays omitted")
        }
    }

    func testStartupFactsVersionBuildIsAString() throws {
        let facts = makeFacts(machine: "iPhone15,3")
        XCTAssertEqual(facts.appVersionBuild, "42")
        let app = try XCTUnwrap((facts.toJson()["startup"] as? [String: Any])?["app"] as? [String: Any])
        XCTAssertTrue(app["version_build"] is String, "iOS CFBundleVersion is a string, never an integer code")
        XCTAssertFalse(app.keys.contains("version_code"), "Android's integer version code is not applicable")
        XCTAssertFalse(app.keys.contains("api_level"), "API level is not applicable on iOS")
    }

    func testStartupFactsOmitUnknownValues() throws {
        let facts = makeFacts(info: ["CFBundleShortVersionString": "  ",
                                     "CFBundleVersion": ""],
                              simulator: false,
                              machine: "arm64")
        XCTAssertNil(facts.model)
        XCTAssertNil(facts.appVersionName, "a blank version is not a fact; it is omitted")
        XCTAssertNil(facts.appVersionBuild)
        let json = facts.toJson()
        let startup = try XCTUnwrap(json["startup"] as? [String: Any])
        XCTAssertFalse(startup.keys.contains("app"), "unknown app facts are omitted, never guessed")
        let device = try XCTUnwrap(startup["device"] as? [String: Any])
        XCTAssertEqual(Set(device.keys), Set(["manufacturer"]), "omitted facts never appear with placeholder values")
    }

    func testStartupFactsJsonIsPropertyListSerializable() throws {
        let facts = makeFacts(machine: "iPhone15,3").toJson()
        XCTAssertTrue(JSONSerialization.isValidJSONObject(facts))
        let data = try JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys])
        let roundTrip = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(roundTrip.keys), Set(facts.keys))
    }

    // MARK: - Playout observation

    private func playrow(_ kind: String? = "audio", _ fields: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = ["type": "media-playout"]
        if let kind = kind { row["kind"] = kind }
        fields.forEach { row[$0.key] = $0.value }
        return row
    }

    func testPlayoutObservationAbsentStaysObservable() throws {
        let observation = NativeV2PlayoutDiagnostic.observe([:])
        let families = try XCTUnwrap(observation["families"] as? [String: Bool])
        XCTAssertTrue(families.values.allSatisfy { $0 == false })
        let mediaPlayout = try XCTUnwrap(observation["media_playout"] as? [String: Any])
        XCTAssertEqual(mediaPlayout["rows"] as? Int, 0)
        XCTAssertEqual(mediaPlayout["audio_qualified_rows"] as? Int, 0)
        XCTAssertNil(mediaPlayout["fields"], "no representative row means no member types are claimed")
        XCTAssertFalse(mediaPlayout.keys.contains("rows_capped"))
        let tracker = NativeV2PlayoutTracker()
        guard case .observation = tracker.ingest(observation) else {
            return XCTFail("an unchanged first observation is still emitted once")
        }
        guard case .none = tracker.ingest(observation) else {
            return XCTFail("an identical observation is deduped")
        }
        let later = NativeV2PlayoutDiagnostic.observe(["p": playrow("audio", ["totalSamplesCount": 0])])
        guard case .observation = tracker.ingest(later) else {
            return XCTFail("delayed availability is observable, never inferred as unsupported")
        }
    }

    /// JS parity: media-playout is matched without the kind/mediaType audio filter,
    /// so a kind-less playout row still feeds the `play.*` numbers, while a
    /// non-audio qualified row does not mask it (the first row wins as before).
    func testPlayoutNumbersIncludeKindlessRows() {
        let rows: [String: [String: Any]] = [
            "p1": playrow(nil, ["totalSamplesCount": 7,
                                "synthesizedSamplesDuration": 0.25,
                                "totalPlayoutDelay": 0.1,
                                "synthesizedSamplesEvents": 2]),
            "in": ["type": "inbound-rtp", "kind": "audio", "jitter": 0.02],
        ]
        var numbers = NativeV2MediaSnapshot.numbers(rows)
        XCTAssertEqual(numbers["play.totalSamplesCount"], 7)
        XCTAssertEqual(numbers["play.synthesizedSamplesDuration"], 0.25)
        XCTAssertEqual(numbers["play.totalPlayoutDelay"], 0.1)
        XCTAssertEqual(numbers["play.synthesizedSamplesEvents"], 2)
        XCTAssertEqual(numbers["in.jitter"], 0.02)
        // A video-qualified playout row is still taken (no audio filter at all),
        // and only the first media-playout row feeds the numbers.
        let videoRows: [String: [String: Any]] = [
            "p1": playrow("video", ["totalSamplesCount": 3]),
        ]
        numbers = NativeV2MediaSnapshot.numbers(videoRows)
        XCTAssertEqual(numbers["play.totalSamplesCount"], 3)
        // A kind-less row without any numeric members contributes nothing.
        XCTAssertNil(NativeV2MediaSnapshot.numbers(["p": playrow(nil)])["play.totalSamplesCount"])
        XCTAssertTrue(NativeV2MediaSnapshot.numbers([:]).isEmpty)
    }

    /// The representative is the first row in stable row-dictionary-key order ("p1" < "p2");
    /// neither row qualifies as audio (kind is "video"/absent), so the fixture asserts the
    /// representative p1's own fields only — no synthesizedSamplesDuration is borrowed from p2.
    /// Counts stay truthful: rows = 2 total, none qualified.
    func testPlayoutObservationKindGated() throws {
        let rows: [String: [String: Any]] = [
            "p1": playrow("video", ["totalSamplesCount": 5]),
            "p2": playrow(nil, ["totalSamplesCount": 7]),
        ]
        let mediaPlayout = try XCTUnwrap(
            NativeV2PlayoutDiagnostic.observe(rows)["media_playout"] as? [String: Any])
        XCTAssertEqual(mediaPlayout["rows"] as? Int, 2)
        XCTAssertEqual(mediaPlayout["audio_qualified_rows"] as? Int, 0)
        let qualifier = try XCTUnwrap(mediaPlayout["qualifier"] as? [String: Any])
        let kind = try XCTUnwrap(qualifier["kind"] as? [String: Any])
        XCTAssertEqual(kind["present"] as? Bool, true)
        XCTAssertEqual(kind["type"] as? String, "string")
        let mediaType = try XCTUnwrap(qualifier["media_type"] as? [String: Any])
        XCTAssertEqual(mediaType["present"] as? Bool, false)
        XCTAssertNil(mediaType["type"])
        let fields = try XCTUnwrap(mediaPlayout["fields"] as? [String: String])
        XCTAssertEqual(fields["totalSamplesCount"], "number")
        XCTAssertEqual(fields["synthesizedSamplesDuration"], "absent")
        XCTAssertEqual(fields["totalPlayoutDelay"], "absent")
        XCTAssertEqual(fields["synthesizedSamplesEvents"], "absent")
    }

    /// The observation must not depend on the insertion order of the native row dictionary:
    /// identical content under different insertion orders produces the identical
    /// observation, and the row dictionary keys/IDs never appear in the output.
    func testPlayoutObservationIsInsertionOrderIndependent() throws {
        var one: [String: [String: Any]] = [:]
        one["r1"] = playrow("video")
        one["r2"] = playrow("audio", ["totalSamplesCount": 1])
        one["r3"] = playrow(nil)
        var two: [String: [String: Any]] = [:]
        two["r3"] = playrow(nil)
        two["r1"] = playrow("video")
        two["r2"] = playrow("audio", ["totalSamplesCount": 1])
        let first = try XCTUnwrap(
            JSONSerialization.data(withJSONObject: NativeV2PlayoutDiagnostic.observe(one),
                                   options: [.sortedKeys]))
        let second = try XCTUnwrap(
            JSONSerialization.data(withJSONObject: NativeV2PlayoutDiagnostic.observe(two),
                                   options: [.sortedKeys]))
        let text = String(data: first, encoding: .utf8) ?? ""
        XCTAssertEqual(text, String(data: second, encoding: .utf8))
        for key in ["r1", "r2", "r3"] {
            XCTAssertFalse(text.contains(key), "row dictionary keys/IDs are never emitted")
        }
    }

    /// Beyond the sampling bound, counts stay truthful while the representative inspection
    /// stays bounded: the four sorted-prefix rows are unqualified, so no field/type fact is
    /// borrowed from the three qualified rows beyond the cap. No metric values are asserted.
    func testPlayoutObservationBeyondCapBoundsInspection() throws {
        var rows: [String: [String: Any]] = [:]
        for index in 0..<4 {
            rows["u\(index)"] = playrow("video", ["totalPlayoutDelay": "stale"])
        }
        for index in 0..<3 {
            rows["z\(index)"] = playrow("audio", ["totalSamplesCount": 9])
        }
        let mediaPlayout = try XCTUnwrap(
            NativeV2PlayoutDiagnostic.observe(rows)["media_playout"] as? [String: Any])
        XCTAssertEqual(mediaPlayout["rows"] as? Int, 7)
        XCTAssertEqual(mediaPlayout["audio_qualified_rows"] as? Int, 3)
        XCTAssertEqual(mediaPlayout["rows_capped"] as? Bool, true)
        let fields = try XCTUnwrap(mediaPlayout["fields"] as? [String: String])
        XCTAssertEqual(fields["totalPlayoutDelay"], "string")
        XCTAssertEqual(fields["totalSamplesCount"], "absent")
        XCTAssertEqual(fields["synthesizedSamplesDuration"], "absent")
        XCTAssertEqual(fields["synthesizedSamplesEvents"], "absent")
        let qualifier = try XCTUnwrap(mediaPlayout["qualifier"] as? [String: Any])
        let kind = try XCTUnwrap(qualifier["kind"] as? [String: Any])
        XCTAssertEqual(kind["present"] as? Bool, true)
        XCTAssertEqual(kind["type"] as? String, "string")
    }

    func testPlayoutObservationValueTypes() throws {
        let rows: [String: [String: Any]] = [
            "p": playrow("audio", [
                "totalSamplesCount": 0,
                "synthesizedSamplesDuration": Double.nan,
                "totalPlayoutDelay": "not-a-number",
                "synthesizedSamplesEvents": true,
            ]),
        ]
        let mediaPlayout = try XCTUnwrap(
            NativeV2PlayoutDiagnostic.observe(rows)["media_playout"] as? [String: Any])
        let memberFields = try XCTUnwrap(mediaPlayout["fields"] as? [String: String])
        XCTAssertEqual(memberFields["totalSamplesCount"], "number", "a measured zero is a number, not an absence")
        XCTAssertEqual(memberFields["synthesizedSamplesDuration"], "non-finite-number")
        XCTAssertEqual(memberFields["totalPlayoutDelay"], "string")
        XCTAssertEqual(memberFields["synthesizedSamplesEvents"], "boolean")
    }

    /// Truthful totals: `rows` reports all actual media-playout rows (6), and
    /// `audio_qualified_rows` counts over all of them; the cap bounds only the
    /// representative inspection, flagged by `rows_capped`.
    func testPlayoutObservationRowCap() throws {
        var rows: [String: [String: Any]] = [:]
        for index in 0..<6 {
            rows["p\(index)"] = playrow("audio")
        }
        let mediaPlayout = try XCTUnwrap(
            NativeV2PlayoutDiagnostic.observe(rows)["media_playout"] as? [String: Any])
        XCTAssertEqual(mediaPlayout["rows"] as? Int, 6)
        XCTAssertEqual(mediaPlayout["rows_capped"] as? Bool, true)
        XCTAssertEqual(mediaPlayout["audio_qualified_rows"] as? Int, 6)
    }

    func testPlayoutFlipFlopIsCappedPerCall() {
        let tracker = NativeV2PlayoutTracker()
        // Presence/type facts only: the two fixtures differ in the qualified-row count
        // (1 vs 0), not in any metric value, so the observation legitimately alternates.
        let a = NativeV2PlayoutDiagnostic.observe(["p": playrow("audio", ["totalSamplesCount": 1])])
        let b = NativeV2PlayoutDiagnostic.observe(["p": playrow("video", ["totalSamplesCount": 2])])
        for _ in 0..<(NativeV2PlayoutTracker.emissionCap / 2) {
            guard case .observation = tracker.ingest(a) else { return XCTFail("expected observation") }
            guard case .observation = tracker.ingest(b) else { return XCTFail("expected observation") }
        }
        XCTAssertEqual(tracker.emitted, NativeV2PlayoutTracker.emissionCap)
        guard case .capNotice = tracker.ingest(a) else { return XCTFail("expected the single cap notice") }
        guard case .none = tracker.ingest(b) else { return XCTFail("expected silence after the notice") }
        XCTAssertTrue(tracker.capNoticed)
        tracker.resetObservation()
        guard case .none = tracker.ingest(b) else { return XCTFail("cap survives peer replacement") }
        XCTAssertEqual(tracker.emitted, NativeV2PlayoutTracker.emissionCap)
    }

    // MARK: - Route fact retention through full media snapshots

    /// The structured `input_device` object is never emitted on iOS: its required
    /// `muted` field is an OS/browser-mute the SDK cannot measure and the contract
    /// requires all InputDevice fields together. The measured count and the
    /// selected-output label remain, and `input_device_changed` events still carry the
    /// selected input's id/label from the owner path (gated, verified in a later phase).
    func testInputDeviceObjectIsOmittedAndMeasuredFactsSurviveLaterSnapshots() {
        let first = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: 2, outputLabel: "Built-in Receiver")
        XCTAssertEqual(first["input_device_count"] as? Double, 2)
        XCTAssertEqual(first["output_device_label"] as? String, "Built-in Receiver")
        XCTAssertFalse(first.keys.contains("input_device"), "input_device is omitted, never fabricated")
        XCTAssertFalse(first.keys.contains("ready_state"))
        XCTAssertFalse(first.keys.contains("muted"))
        let later = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: 2, outputLabel: "Built-in Receiver")
        XCTAssertEqual(later["input_device_count"] as? Double, 2)
        XCTAssertEqual(later["output_device_label"] as? String, "Built-in Receiver")
        XCTAssertFalse(later.keys.contains("input_device"), "omission holds through every later snapshot")
    }

    func testMeasuredEmptyInventoryIsZeroNotUnknown() {
        let measured = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: 0, outputLabel: nil)
        XCTAssertEqual(measured["input_device_count"] as? Double, 0, "a measured inventory, even empty, reports 0")
        XCTAssertFalse(measured.keys.contains("output_device_label"))
        XCTAssertFalse(measured.keys.contains("input_device"))
        let unknown = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: nil, outputLabel: nil)
        XCTAssertFalse(unknown.keys.contains("input_device_count"), "nil means unknown: omitted, never 0")
    }

    func testStatisticsReportFactsWinOverCache() {
        let merged = NativeV2MediaSnapshot.mediaWithRetainedFacts(
            ["input_device_count": 5.0, "output_device_label": "Reported"],
            inputDeviceCount: 2, outputLabel: "Cached")
        XCTAssertEqual(merged["input_device_count"] as? Double, 5)
        XCTAssertEqual(merged["output_device_label"] as? String, "Reported")
    }

    func testOutputDeviceCountIsNeverSynthesized() {
        let merged = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: 3, outputLabel: "Speaker")
        XCTAssertFalse(merged.keys.contains("output_device_count"),
                       "currentRoute.outputs is a selection, not an inventory: no count is invented")
    }

    func testCallIsolationSharesOsWideFacts() {
        let count = Double(4)
        let label = "Built-in Speaker"
        let callOne = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: count, outputLabel: label)
        let callTwo = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: count, outputLabel: label)
        XCTAssertEqual(callOne["input_device_count"] as? Double, callTwo["input_device_count"] as? Double)
        XCTAssertEqual(callOne["output_device_label"] as? String, callTwo["output_device_label"] as? String)
    }

    // MARK: - tcp_type ICE field mapping

    func testCandidateTcpTypeFromSdp() {
        let tcp = NativeV2MediaSnapshot.candidate(
            "candidate:2 1 tcp 1518280447 192.168.0.2 9 typ host tcptype passive")
        XCTAssertEqual(tcp?.tcpType, "passive")
        let tcpWithoutType = NativeV2MediaSnapshot.candidate(
            "candidate:3 1 tcp 1518280447 192.168.0.3 9 typ host")
        XCTAssertNil(tcpWithoutType?.tcpType)
        let tcpUnknownType = NativeV2MediaSnapshot.candidate(
            "candidate:4 1 tcp 1518280447 192.168.0.4 9 typ host tcptype exotic")
        XCTAssertNil(tcpUnknownType?.tcpType)
        let udp = NativeV2MediaSnapshot.candidate(
            "candidate:1 1 udp 2130706431 192.168.0.1 5001 typ host")
        XCTAssertNil(udp?.tcpType, "a UDP candidate never reports tcp_type")
        XCTAssertEqual(udp?.candidateType, "host")
        XCTAssertEqual(udp?.priority, 2_130_706_431)
        XCTAssertEqual(udp?.port, 5001)
    }

    func testSelectedCandidateTcpTypeFromStats() {
        let rows: [String: [String: Any]] = [
            "tr": ["type": "transport", "dtlsState": "connected", "selectedCandidatePairId": "pair"],
            "pair": ["type": "candidate-pair", "localCandidateId": "l", "remoteCandidateId": "r"],
            "l": ["type": "local-candidate", "candidateType": "host", "protocol": "tcp", "tcpType": "so",
                  "address": "10.0.0.1", "port": 9],
            "r": ["type": "remote-candidate", "candidateType": "srflx", "protocol": "udp",
                  "address": "203.0.113.5", "port": 5000],
        ]
        let fields = NativeV2MediaSnapshot.fields(rows)
        XCTAssertEqual((fields["local_candidate"] as? [String: Any])?["tcp_type"] as? String, "so")
        XCTAssertFalse((fields["remote_candidate"] as? [String: Any])?.keys.contains("tcp_type") ?? true,
                       "a UDP candidate never reports tcp_type")
    }

    // MARK: - Effective ICE server count (already-correct parity regression)

    func testServerConfigurationExpandsEffectiveIceServers() {
        let defaults = TxServerConfiguration()
        XCTAssertEqual(defaults.webRTCIceServers.count, InternalConfig.default.prodWebRTCIceServers.count,
                       "the default configuration expands to the full production server list")
        let custom = [RTCIceServer(urlStrings: ["stun:stun.example.com"]),
                      RTCIceServer(urlStrings: ["turn:turn.example.com"], username: "u", credential: "ignored-in-report")]
        let configured = TxServerConfiguration(webRTCIceServers: custom)
        XCTAssertEqual(configured.webRTCIceServers.count, 2,
                       "the app's own list is used as-is, never re-expanded or hardcoded")
        let rebuilt = TxServerConfiguration(signalingServer: nil,
                                            webRTCIceServers: configured.webRTCIceServers,
                                            environment: configured.environment,
                                            pushMetaData: nil,
                                            region: .auto)
        XCTAssertEqual(rebuilt.webRTCIceServers.count, 2,
                       "a reconnect rebuild preserves the effective server list")
        let development = TxServerConfiguration(environment: .development)
        XCTAssertEqual(development.webRTCIceServers.count, InternalConfig.default.devWebRTCIceServers.count)
    }

    // MARK: - Startup payload producers (B4)

    private func startupFactsJSON() -> [String: Any] {
        NativeV2StartupFacts(
            manufacturer: "Apple",
            model: "iPhone15,3",
            simulator: false,
            osVersion: "17.5.1",
            appPackage: "com.example.app",
            appVersionName: "1.2.3",
            appVersionBuild: "42",
            sdkVersion: "4.2.3",
            sdkBuildDebug: false).toJson()
    }

    /// The sdk_creation_started producer payload: all 21 SdkOptions keys with wire-format
    /// enum strings, unknown nullable options as NSNull, an empty raw_client_options, and
    /// the measured facts as `extra` with single `startup` nesting. The Kotlin-owned
    /// decode (AppleV2Values.sdkCreationStarted) runs at runtime against the matching
    /// framework; these sources pin the Swift-side producer shape only.
    func testCreationStartedPayloadCarriesAllTwentyOneOptionsAndStartupExtra() throws {
        let facts = startupFactsJSON()
        let payload = NativeV2StartupPayloads.creationStarted(
            login: nil, debug: false, loginType: "gencred", trickleIce: true,
            forceRelayCandidate: false, pushWhenActive: true, pushProvider: "none",
            telemetryEnabled: true, facts: facts)
        let options = try XCTUnwrap(payload["options"] as? [String: Any])
        XCTAssertEqual(options.count, 21)
        XCTAssertEqual(Set(options.keys), Set([
            "login", "debug", "login_type", "explicit_rtc_provided", "use_canary",
            "skip_trailing", "region", "keep_connection_alive_on_socket_close",
            "hangup_on_before_unload", "trickle_ice", "prefetch_ice_candidates",
            "force_relay_candidate", "muted_mic_on_start", "push_when_active",
            "early_sdp_answer", "media_permissions_recovery", "ice_servers",
            "custom_ice_servers", "push_provider", "log_level", "telemetry_enabled",
        ]))
        for unknownKey in ["login", "use_canary", "region", "keep_connection_alive_on_socket_close",
                           "hangup_on_before_unload", "prefetch_ice_candidates", "muted_mic_on_start",
                           "early_sdp_answer", "media_permissions_recovery"] {
            XCTAssertTrue(options[unknownKey] is NSNull, "\(unknownKey) is an explicit null, never a fabricated value")
        }
        XCTAssertEqual(options["debug"] as? Bool, false)
        XCTAssertEqual(options["explicit_rtc_provided"] as? Bool, false)
        XCTAssertEqual(options["skip_trailing"] as? Bool, false)
        XCTAssertEqual(options["trickle_ice"] as? Bool, true)
        XCTAssertEqual(options["force_relay_candidate"] as? Bool, false)
        XCTAssertEqual(options["push_when_active"] as? Bool, true)
        XCTAssertEqual(options["custom_ice_servers"] as? Bool, false)
        XCTAssertEqual(options["telemetry_enabled"] as? Bool, true)
        XCTAssertEqual(options["login_type"] as? String, "gencred")
        XCTAssertEqual(options["push_provider"] as? String, "none")
        XCTAssertEqual(options["log_level"] as? String, "info")
        let iceServers = try XCTUnwrap(options["ice_servers"] as? [Any])
        XCTAssertTrue(iceServers.isEmpty)
        let rawClientOptions = try XCTUnwrap(payload["raw_client_options"] as? [String: Any])
        XCTAssertTrue(rawClientOptions.isEmpty)
        let extra = try XCTUnwrap(payload["extra"] as? [String: Any])
        XCTAssertEqual(Set(extra.keys), Set(facts.keys), "extra is the facts dict itself, single startup nesting")
        XCTAssertNotNil(extra["startup"])
    }

    /// The sdk_created producer payload carries the exact creation duration, the SDK
    /// instance id, and the same measured facts as `extra` (single nesting).
    func testCreatedPayloadCarriesDurationInstanceAndStartupExtra() throws {
        let facts = startupFactsJSON()
        let payload = NativeV2StartupPayloads.created(durationMs: 42.0, sdkInstanceId: "instance-id", facts: facts)
        XCTAssertEqual(payload["creation_duration_ms"] as? Double, 42.0)
        XCTAssertEqual(payload["sdk_instances"] as? [String], ["instance-id"])
        let extra = try XCTUnwrap(payload["extra"] as? [String: Any])
        XCTAssertEqual(Set(extra.keys), Set(facts.keys))
        XCTAssertNotNil(extra["startup"])
    }

    /// Login semantics are preserved through the producer: any provided login value
    /// passes through as a string regardless of login_type (the owner maps token logins
    /// to `login = config.sipUser`, which is nil unless the app set one, so the
    /// token-without-login fixture stays an explicit null); the produced login_type
    /// strings are the wire names the Kotlin enum accepts.
    func testCreationStartedPayloadMapsLoginVariants() throws {
        let facts = startupFactsJSON()
        for (loginType, login) in [("token", Optional<String>.none),
                                   ("token", Optional("synthetic-token-login")),
                                   ("sip_credentials", Optional("fixture-user")),
                                   ("gencred", Optional("gencred-fixture"))] {
            let payload = NativeV2StartupPayloads.creationStarted(
                login: login, debug: false, loginType: loginType, trickleIce: false,
                forceRelayCandidate: false, pushWhenActive: false, pushProvider: "apns",
                telemetryEnabled: true, facts: facts)
            let options = try XCTUnwrap(payload["options"] as? [String: Any])
            if let expected = login {
                XCTAssertEqual(options["login"] as? String, expected)
            } else {
                XCTAssertTrue(options["login"] is NSNull)
            }
            XCTAssertEqual(options["login_type"] as? String, loginType)
            XCTAssertEqual(options["push_provider"] as? String, "apns")
        }
    }

    /// Both producer payloads serialize to JSON text well under the Kotlin factory's
    /// 16 KiB byte bound and round-trip with their key sets intact.
    func testStartupPayloadsSerialiseWithinFactoryBound() throws {
        let facts = startupFactsJSON()
        for payload in [
            NativeV2StartupPayloads.creationStarted(
                login: "fixture-user", debug: false, loginType: "sip_credentials", trickleIce: true,
                forceRelayCandidate: true, pushWhenActive: false, pushProvider: "none",
                telemetryEnabled: false, facts: facts),
            NativeV2StartupPayloads.created(durationMs: 0.0, sdkInstanceId: "instance-id", facts: facts),
        ] {
            XCTAssertTrue(JSONSerialization.isValidJSONObject(payload))
            let data = try XCTUnwrap(try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            XCTAssertLessThanOrEqual(data.count, 16 * 1024)
            let roundTrip = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(roundTrip.keys), Set(payload.keys))
        }
    }

    // MARK: - Safe JSON bridging

    func testAllNativeMetadataDictionariesSerializeSafely() throws {
        let facts = makeFacts(machine: "iPhone15,3").toJson()
        let observation = NativeV2PlayoutDiagnostic.observe([
            "p": playrow("audio", ["totalSamplesCount": 0, "synthesizedSamplesDuration": 0.25]),
        ])
        let media = NativeV2MediaSnapshot.mediaWithRetainedFacts([:],
            inputDeviceCount: 1, outputLabel: "Receiver")
        XCTAssertFalse(media.keys.contains("input_device"))
        for payload in [facts, observation, media] {
            XCTAssertTrue(JSONSerialization.isValidJSONObject(payload),
                          "dict -> JSON text must always succeed before the Kotlin-owned decode")
            let data = try XCTUnwrap(try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            let roundTrip = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(roundTrip.keys), Set(payload.keys))
        }
    }
}
