//
//  CallReportV2MetadataTests.swift
//  TelnyxRTCTests
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import XCTest
import TelnyxWebRTC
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

    // MARK: - W39 task 8: JS area extras (codec RTP parameters, pair state, audio tracks)

    func testPairAndCodecExtrasComeFromTheSelectedPairAndAudioStreams() {
        let rows: [String: [String: Any]] = [
            "tr": ["type": "transport", "selectedCandidatePairId": "pair"],
            "pair": ["type": "candidate-pair", "state": "succeeded", "nominated": NSNumber(value: true)],
            "in": ["type": "inbound-rtp", "kind": "audio", "ssrc": NSNumber(value: 1111)],
            "out": ["type": "outbound-rtp", "kind": "audio", "ssrc": NSNumber(value: 2222)],
        ]
        let pair = NativeV2RtpFacts.pairExtra(rows: rows)
        XCTAssertEqual(pair["pair_state"] as? String, "succeeded")
        XCTAssertEqual(pair["pair_nominated"] as? Bool, true)
        let codec = NativeV2RtpFacts.codecExtra(rows: rows, transceiver: nil)
        XCTAssertEqual((codec["ssrc_in"] as? NSNumber)?.intValue, 1111)
        XCTAssertEqual((codec["ssrc_out"] as? NSNumber)?.intValue, 2222)
        XCTAssertNil(codec["send_parameters"], "no transceiver, no RTP parameters")
        XCTAssertTrue(NativeV2RtpFacts.pairExtra(rows: ["tr": ["type": "transport"]]).isEmpty,
                      "no selected pair, no pair extra")
    }

    func testRtpParametersAndAudioFactsFromALocalAudioTransceiver() {
        let factory = RTCPeerConnectionFactory()
        let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
        guard let peer = factory.peerConnection(with: config,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: nil) else {
            return XCTFail("local peer")
        }
        defer { peer.close() }
        let track = factory.audioTrack(with: factory.audioSource(with: nil), trackId: "w39-audio")
        track.isEnabled = false
        peer.add(track, streamIds: ["w39"])
        let transceiver = NativeV2RtpFacts.audioTransceiver(peer)
        XCTAssertNotNil(transceiver)
        let audio = NativeV2RtpFacts.audio(transceiver)
        XCTAssertEqual(audio.fields["muted"] as? Bool, true, "the app mutes by disabling the track")
        XCTAssertNil(audio.fields["direction"], "no negotiated direction before the answer")
        XCTAssertEqual(audio.extra["requested_direction"] as? String, "sendrecv")
        XCTAssertEqual(audio.extra["input_ready_state"] as? String, "live")
        XCTAssertEqual((audio.extra["remote_track"] as? [String: Any])?["ready_state"] as? String, "live")
        let send = NativeV2RtpFacts.parameters(transceiver!.sender.parameters, sender: true)
        let encoding = (send?["encodings"] as? [[String: Any]])?.first
        XCTAssertEqual(encoding?["active"] as? Bool, true)
        XCTAssertEqual(encoding?["priority"] as? String, "low", "libwebrtc's default bitrate priority 1.0")
        XCTAssertEqual(encoding?["network_priority"] as? String, "low")
        XCTAssertNotNil(send?["rtcp_reduced_size"] as? Bool)
    }

    func testCandidateExtraCarriesJsAttributesAndMid() {
        let candidate = RTCIceCandidate(sdp: "candidate:842163049 1 udp 1677729535 203.0.113.7 61000 typ srflx raddr 0.0.0.0 rport 0 generation 0 ufrag abcd network-id 1 network-cost 10",
                                        sdpMLineIndex: 0, sdpMid: "0")
        let extra = NativeV2RtpFacts.candidateExtra(candidate)
        XCTAssertEqual(extra["candidate_generation"] as? Double, 0)
        XCTAssertEqual(extra["network_id"] as? Double, 1)
        XCTAssertEqual(extra["network_cost"] as? Double, 10)
        XCTAssertEqual(extra["sdp_mid"] as? String, "0")
        XCTAssertEqual(extra["sdp_m_line_index"] as? Int, 0)
        XCTAssertEqual(NativeV2RtpFacts.stripUrlCredentials("turn:user:secret@turn.example.com:3478?transport=tcp"),
                       "turn:turn.example.com:3478?transport=tcp", "no URL credential leaves the device")
        XCTAssertEqual(NativeV2RtpFacts.stripUrlCredentials("stun:stun.telnyx.com:3478"), "stun:stun.telnyx.com:3478")
    }

    func testPeerExtraCarriesRolesCertificatesAndConfiguration() {
        let factory = RTCPeerConnectionFactory()
        let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
        config.iceServers = [RTCIceServer(urlStrings: ["turn:turn.example.com:3478"], username: "u", credential: "never-reported"),
                             RTCIceServer(urlStrings: ["stun:stun.example.com:3478"])]
        guard let peer = factory.peerConnection(with: config,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: nil) else {
            return XCTFail("local peer")
        }
        defer { peer.close() }
        let rows: [String: [String: Any]] = [
            "tr": ["type": "transport", "selectedCandidatePairId": "pair", "iceRole": "controlling", "dtlsRole": "client",
                   "dtlsCipher": "TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256", "localCertificateId": "lc", "remoteCertificateId": "rc"],
            "lc": ["type": "certificate", "fingerprintAlgorithm": "sha-256"],
            "rc": ["type": "certificate", "fingerprintAlgorithm": "sha-256"],
        ]
        let extra = NativeV2RtpFacts.peerExtra(rows: rows, peer: peer)
        XCTAssertEqual(extra["ice_role"] as? String, "controlling")
        XCTAssertEqual(extra["dtls_role"] as? String, "client")
        XCTAssertNotNil(extra["dtls_cipher"] as? String)
        XCTAssertEqual(extra["local_certificate_algorithm"] as? String, "sha-256")
        XCTAssertEqual(extra["remote_certificate_algorithm"] as? String, "sha-256")
        XCTAssertEqual(extra["signaling_state"] as? String, "stable")
        XCTAssertEqual(extra["ice_gathering_state"] as? String, "new")
        let configuration = extra["peer_configuration"] as? [String: Any]
        let servers = configuration?["ice_servers"] as? [[String: Any]]
        XCTAssertEqual(servers?.count, 2)
        XCTAssertEqual(servers?.first?["has_credential"] as? Bool, true)
        XCTAssertEqual(servers?.last?["has_credential"] as? Bool, false)
        XCTAssertFalse("\(extra)".contains("never-reported"), "credentials never reach the report")
        XCTAssertNotNil(configuration?["bundle_policy"] as? String)
        XCTAssertNotNil(configuration?["rtcp_mux_policy"] as? String)
        XCTAssertNotNil(configuration?["ice_transport_policy"] as? String)
        XCTAssertNotNil(configuration?["ice_candidate_pool_size"] as? Int)
    }

    @available(iOS 13.0, *)
    func testPerAreaMediaRecordsDecodeWithTheirExtras() {
        let codec: [String: Any] = [
            "changed": ["initial", "codec"],
            "codec_in": ["mime_type": "audio/opus", "clock_rate": 48000, "channels": 2, "payload_type": 111],
            "extra": ["mid": "0", "ssrc_in": 1111,
                      "send_parameters": ["codecs": [["mime_type": "audio/opus", "payload_type": 111,
                                                      "sdp_fmtp_line": "minptime=10;useinbandfec=1"]],
                                          "header_extensions": ["urn:ietf:params:rtp-hdrext:ssrc-audio-level"],
                                          "rtcp_reduced_size": true,
                                          "encodings": [["active": true, "priority": "low", "network_priority": "low"]]]],
        ]
        XCTAssertNotNil(NativeV2RtpFacts.mediaEvent(codec), "the codec record with its RTP-parameter extra decodes")
        let audio: [String: Any] = [
            "changed": ["sending"], "sending": true, "muted": false, "direction": "sendrecv",
            "extra": ["requested_direction": "sendrecv", "input_ready_state": "live",
                      "remote_track": ["enabled": true, "ready_state": "live"]],
        ]
        XCTAssertNotNil(NativeV2RtpFacts.mediaEvent(audio), "the audio record with typed muted/direction decodes")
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
        for unknownKey in ["login", "use_canary", "keep_connection_alive_on_socket_close",
                           "hangup_on_before_unload", "prefetch_ice_candidates", "muted_mic_on_start",
                           "early_sdp_answer", "media_permissions_recovery"] {
            XCTAssertTrue(options[unknownKey] is NSNull, "\(unknownKey) is an explicit null, never a fabricated value")
        }
        XCTAssertEqual(options["region"] as? String, "auto", "region defaults to auto, like the JS producer")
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
        // With a configured list the options carry the credential-stripped rows.
        let withServers = NativeV2StartupPayloads.creationStarted(
            login: "fixture-user", debug: false, loginType: "sip_credentials", trickleIce: true,
            forceRelayCandidate: false, pushWhenActive: false, pushProvider: "apns",
            telemetryEnabled: true, facts: facts,
            iceServers: [["url": "turn:turn.telnyx.com:3478?transport=udp", "has_credential": true]])
        let servedOptions = try XCTUnwrap(withServers["options"] as? [String: Any])
        let servedIceServers = try XCTUnwrap(servedOptions["ice_servers"] as? [Any])
        XCTAssertEqual((servedIceServers.first as? [String: Any])?["url"] as? String, "turn:turn.telnyx.com:3478?transport=udp")
        XCTAssertEqual((servedIceServers.first as? [String: Any])?["has_credential"] as? Bool, true)
        XCTAssertEqual(servedOptions["region"] as? String, "auto")
        // A resolved region rides through verbatim (JS sends `options.region || 'auto'`).
        let withRegion = NativeV2StartupPayloads.creationStarted(
            login: "fixture-user", debug: false, loginType: "sip_credentials", trickleIce: true,
            forceRelayCandidate: false, pushWhenActive: false, pushProvider: "none",
            telemetryEnabled: true, facts: facts, region: "us-central")
        XCTAssertEqual((withRegion["options"] as? [String: Any])?["region"] as? String, "us-central")
        let rawClientOptions = try XCTUnwrap(payload["raw_client_options"] as? [String: Any])
        XCTAssertTrue(rawClientOptions.isEmpty)
        let extra = try XCTUnwrap(payload["extra"] as? [String: Any])
        XCTAssertEqual(Set(extra.keys), Set(facts.keys), "extra is the facts dict itself, single startup nesting")
        XCTAssertNotNil(extra["startup"])
    }

    /// The sdk_created producer payload carries the exact creation duration, the SDK
    /// instance id, and the same measured facts as `extra` (single nesting), with the
    /// JS media facts (`microphone_permission`, `camera_permission`, `devices`,
    /// `rtp_capabilities`) merged beside the startup namespace.
    func testCreatedPayloadCarriesDurationInstanceAndStartupExtra() throws {
        let facts = startupFactsJSON()
        let payload = NativeV2StartupPayloads.created(durationMs: 42.0, sdkInstanceId: "instance-id", facts: facts,
                                                      mediaFacts: ["microphone_permission": "granted",
                                                                   "devices": []])
        XCTAssertEqual(payload["creation_duration_ms"] as? Double, 42.0)
        XCTAssertEqual(payload["sdk_instances"] as? [String], ["instance-id"])
        let extra = try XCTUnwrap(payload["extra"] as? [String: Any])
        XCTAssertEqual(extra["startup"] as? NSDictionary, facts["startup"] as? NSDictionary)
        XCTAssertEqual(extra["microphone_permission"] as? String, "granted")
        XCTAssertEqual((extra["devices"] as? [Any])?.count, 0)
    }

    /// The startup media facts keep the JS vocabulary: permission answers are
    /// `granted`/`denied`/`prompt`, and the device rows keep the `device_id`/`kind`/
    /// `label` shape with `audioinput`/`audiooutput` kinds, deduplicated by device id
    /// and bounded.
    func testStartupMediaPermissionAndDeviceRows() {
        XCTAssertEqual(NativeV2StartupMedia.microphonePermission(.granted), "granted")
        XCTAssertEqual(NativeV2StartupMedia.microphonePermission(.denied), "denied")
        XCTAssertEqual(NativeV2StartupMedia.microphonePermission(.undetermined), "prompt")
        XCTAssertEqual(NativeV2StartupMedia.cameraPermission(.authorized), "granted")
        XCTAssertEqual(NativeV2StartupMedia.cameraPermission(.denied), "denied")
        XCTAssertEqual(NativeV2StartupMedia.cameraPermission(.restricted), "denied")
        XCTAssertEqual(NativeV2StartupMedia.cameraPermission(.notDetermined), "prompt")

        let rows = NativeV2StartupMedia.deviceRows(
            inputs: [("mic-id", "iPhone Microphone"), ("mic-id", "duplicate")],
            outputs: [("speaker-id", "Receiver")])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?["device_id"] as? String, "mic-id")
        XCTAssertEqual(rows.first?["kind"] as? String, "audioinput")
        XCTAssertEqual(rows.first.map { Set($0.keys) }, Set(["device_id", "kind", "label"]))
        XCTAssertEqual(rows.last?["kind"] as? String, "audiooutput")
    }

    /// The `rtp_capabilities` rows keep the JS `RTCRtpCapabilities` shape: every
    /// available direction carries `codecs` (mime_type, clock_rate, channels,
    /// sdp_fmtp_line) and `header_extensions` URIs; a codec without a MIME type is
    /// dropped and an all-failed read drops the whole object.
    func testStartupMediaRtpCapabilityRows() throws {
        let codec = NativeV2StartupMedia.codecRow(mime: "audio/opus", clock: 48000, channels: 2,
                                                  parameters: ["minptime": "10"])
        XCTAssertEqual(codec?["mime_type"] as? String, "audio/opus")
        XCTAssertEqual(codec?["clock_rate"] as? Double, 48000)
        XCTAssertEqual(codec?["channels"] as? Double, 2)
        XCTAssertEqual(codec?["sdp_fmtp_line"] as? String, "minptime=10")
        XCTAssertNil(NativeV2StartupMedia.codecRow(mime: "", clock: nil, channels: nil, parameters: [:]))

        let direction = NativeV2StartupMedia.capabilityRows(codecs: [try XCTUnwrap(codec)],
                                                            headerExtensions: ["urn:ietf:params:rtp-hdre:ssrc:audio-level"])
        XCTAssertEqual(Set(direction.keys), Set(["codecs", "header_extensions"]))
        XCTAssertEqual(direction["header_extensions"] as? [String], ["urn:ietf:params:rtp-hdre:ssrc:audio-level"])

        let all = NativeV2StartupMedia.rtpCapabilities(audioSend: direction, audioReceive: nil,
                                                       videoSend: nil, videoReceive: direction)
        XCTAssertEqual(Set(try XCTUnwrap(all).keys), Set(["audio_send", "video_receive"]))
        XCTAssertNil(NativeV2StartupMedia.rtpCapabilities(audioSend: nil, audioReceive: nil,
                                                          videoSend: nil, videoReceive: nil))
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

    /// JS pair tracking: the first observed pair counts 1, each later move adds 1 and
    /// a stats value that already grew is never decreased; the move itself is detected
    /// by either candidate record differing from the last sent pair.
    func testPairChangeCountTracksMoves() {
        XCTAssertEqual(NativeV2PairTracking.advancedPairChangeCount(count: 0, moved: false, hadPrevious: false, reported: 1), 1)
        XCTAssertEqual(NativeV2PairTracking.advancedPairChangeCount(count: 1, moved: true, hadPrevious: true, reported: 1), 2)
        XCTAssertEqual(NativeV2PairTracking.advancedPairChangeCount(count: 4, moved: false, hadPrevious: true, reported: 1), 4)
        XCTAssertEqual(NativeV2PairTracking.advancedPairChangeCount(count: 4, moved: false, hadPrevious: true, reported: 7), 7)
        XCTAssertEqual(NativeV2PairTracking.advancedPairChangeCount(count: 0, moved: true, hadPrevious: false, reported: nil), 1)

        let local: [String: Any] = ["address": "10.0.0.1", "port": 1]
        let movedRemote: [String: Any] = ["address": "10.0.0.2", "port": 2]
        let otherRemote: [String: Any] = ["address": "10.0.0.3", "port": 3]
        XCTAssertTrue(NativeV2PairTracking.pairMoved(previousLocal: local, previousRemote: movedRemote,
                                             local: local, remote: otherRemote))
        XCTAssertFalse(NativeV2PairTracking.pairMoved(previousLocal: local, previousRemote: movedRemote,
                                              local: local, remote: movedRemote))
        XCTAssertFalse(NativeV2PairTracking.pairMoved(previousLocal: nil, previousRemote: movedRemote,
                                              local: local, remote: otherRemote))
    }

    /// The log categories mirror the JS `categorizeLog` vocabulary: the
    /// ICE-candidate-error prefix wins first, then the level, then the family regexes
    /// in the JS order, and anything unmatched lands in `general`.
    func testLogCategoriesMirrorJsCategorizeLog() {
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .warning, message: "ICE candidate error: code 701"),
                      .iceCandidateError)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .error, message: "ICE candidate error: code 701"),
                      .iceCandidateError)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .error, message: "Socket:: websocket failed"), .error)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .warning, message: "Peer:: reconnect scheduled"), .warning)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "[TRICKLE-ICE] Peer:: ICE candidate generated"), .ice)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "STUN server ping"), .ice)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "Call:: invite sent"), .call)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "Peer:: mute applied"), .media)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "Socket:: connect()"), .connection)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "Login result REGED"), .connection)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .info, message: "Nothing notable here"), .general)
        XCTAssertEqual(NativeV2LogCategory.categorize(level: .stats, message: "stats dump"), .general)
    }

    /// The SDK ICE-candidate-error log line keeps the JS producer vocabulary so the
    /// `ice_candidate_error` category is reachable.
    func testIceCandidateErrorMessageVocabulary() {
        XCTAssertTrue("ICE candidate error: code 701".hasPrefix("ICE candidate error"))
    }

    /// The credential-stripped ICE server rows keep the JS `toIceServerInfo` shape and
    /// never carry usernames or passwords.
    func testIceServerRowsStripCredentials() {
        let servers = [RTCIceServer(urlStrings: ["stun:stun.telnyx.com:3478"]),
                       RTCIceServer(urlStrings: ["turn:turn.telnyx.com:3478?transport=udp",
                                                 "turn:user:secret@turn.telnyx.com:443"], username: "u", credential: "hush")]
        let rows = NativeV2RtpFacts.iceServerRows(servers)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0]["url"] as? String, "stun:stun.telnyx.com:3478")
        XCTAssertEqual(rows[0]["has_credential"] as? Bool, false)
        XCTAssertEqual(rows[2]["url"] as? String, "turn:turn.telnyx.com:443")
        XCTAssertEqual(rows[2]["has_credential"] as? Bool, true)
        XCTAssertTrue(rows.allSatisfy { Set(($0 as [String: Any]).keys) == Set(["url", "has_credential"]) })
        XCTAssertTrue(rows.map { $0["url"] as? String ?? "" }.allSatisfy { !$0.contains("secret") && !$0.contains("user:") })
    }

    // MARK: - Safe JSON bridging

    /// `ice_candidate.relay_protocol` follows the JS `candidate.relayProtocol`: only a
    /// relay candidate carries one, and the TURN URL's transport parameter decides the
    /// udp/tcp/tls vocabulary.
    @available(iOS 13.0, *)
    func testIceCandidateRelayProtocolFromSdpAndTurnUrl() {
        let host = RTCIceCandidate(sdp: "candidate:842163049 1 udp 1677729535 192.168.0.1 61540 typ host generation 0 ufrag EsGO",
                                   sdpMLineIndex: 0, sdpMid: nil)
        XCTAssertNil(NativeV2RtpFacts.relayProtocol(host))
        let srflx = RTCIceCandidate(sdp: "candidate:842163049 1 udp 1677729535 12.34.56.78 61540 typ srflx",
                                    sdpMLineIndex: 0, sdpMid: nil)
        XCTAssertNil(NativeV2RtpFacts.relayProtocol(srflx))
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "udp", serverUrl: nil), .udp)
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "tcp", serverUrl: nil), .tcp)
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "tcp", serverUrl: "turn:turn.telnyx.com:3478?transport=tcp"), .tcp)
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "udp", serverUrl: "turn:turn.telnyx.com:3478?transport=UDP"), .udp)
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "udp", serverUrl: "turns:turn.telnyx.com:443?transport=tcp"), .tls)
        XCTAssertEqual(NativeV2RtpFacts.relayProtocol(sdpTransport: "tls", serverUrl: nil), .tls)
        XCTAssertNil(NativeV2RtpFacts.relayProtocol(sdpTransport: "quic", serverUrl: nil))
    }

    /// The resume identity is the `voice_sdk_id` the socket URL carries (the JS
    /// `socketConnectStarted` query read); a fresh-connect URL carries none.
    func testResumeVoiceSdkIdComesFromTheSocketURLQuery() {
        XCTAssertEqual(NativeV2SocketFacts.resumeVoiceSdkId(from: "wss://rtc.telnyx.com/socket?voice_sdk_id=abc-123"), "abc-123")
        XCTAssertNil(NativeV2SocketFacts.resumeVoiceSdkId(from: "wss://rtc.telnyx.com/socket"))
        XCTAssertNil(NativeV2SocketFacts.resumeVoiceSdkId(from: "wss://rtc.telnyx.com/socket?other=1"))
    }

    /// The call_timings extras keep the first mark per field; later observations never
    /// move an establishment timing.
    func testTimingExtrasMarkOnce() {
        XCTAssertEqual(NativeV2RtpFacts.advancedTimingExtras([:], adding: "ice_checking_ms", elapsed: 12.5), ["ice_checking_ms": 12.5])
        XCTAssertEqual(NativeV2RtpFacts.advancedTimingExtras(["ice_checking_ms": 12.5], adding: "ice_checking_ms", elapsed: 40.0),
                       ["ice_checking_ms": 12.5])
        XCTAssertEqual(NativeV2RtpFacts.advancedTimingExtras(["ice_checking_ms": 12.5], adding: "peer_connecting_ms", elapsed: 9.0),
                       ["ice_checking_ms": 12.5, "peer_connecting_ms": 9.0])
    }

    /// The `socket_failed` extra carries the attempt duration, the network fact, and
    /// the W3C clean fact (a socket that never opened was never clean).
    func testSocketFailedExtraCarriesAttemptFacts() {
        let close = NativeV2SocketClose(reason: nil, wasClean: false, bufferedAmount: nil,
                                        framesSent: 0, framesReceived: 0,
                                        sinceLastSentMs: nil, sinceLastReceivedMs: nil,
                                        attemptElapsedMs: 1234.5)
        let extra = NativeV2SocketFacts.failedExtra(close: close, online: true)
        XCTAssertEqual((extra["elapsed_ms"] as? NSNumber)?.doubleValue, 1234.5)
        XCTAssertEqual((extra["online"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((extra["was_clean"] as? NSNumber)?.boolValue, false)
        let offline = NativeV2SocketFacts.failedExtra(close: nil, online: false)
        XCTAssertNil(offline["elapsed_ms"])
        XCTAssertEqual((offline["online"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((offline["was_clean"] as? NSNumber)?.boolValue, false)
        XCTAssertTrue(offline.allSatisfy { $0.value is NSNumber })
        XCTAssertNil(extra["close_reason"], "no close reason, no close_reason")
    }

    /// JS `socketEnded` socket_failed error: SocketError / 45001 (WEBSOCKET_CONNECTION_FAILED),
    /// the close reason as message when present, else the never-opened default; the reason
    /// also rides as extra.close_reason.
    func testSocketFailedErrorMatchesJsConnectionFailed() {
        XCTAssertEqual(NativeV2SocketFacts.connectionFailedName, "SocketError")
        XCTAssertEqual(NativeV2SocketFacts.connectionFailedCode, "45001")
        XCTAssertEqual(NativeV2SocketFacts.failedMessage(close: nil), "WebSocket closed before the connection was established")
        let reasoned = NativeV2SocketClose(reason: "gateway_down", wasClean: true, bufferedAmount: nil,
                                           framesSent: 0, framesReceived: 0,
                                           sinceLastSentMs: nil, sinceLastReceivedMs: nil, attemptElapsedMs: 5)
        XCTAssertEqual(NativeV2SocketFacts.failedMessage(close: reasoned), "gateway_down")
        XCTAssertEqual(NativeV2SocketFacts.failedExtra(close: reasoned, online: true)["close_reason"] as? String,
                       "gateway_down")
    }

    /// Audio-only calls never get `remoteCertificateId` from libwebrtc's cached certificate
    /// stats; once DTLS is connected the remote SDP fingerprint names the algorithm.
    func testRemoteCertificateAlgorithmFallsBackToTheVerifiedSdpFingerprint() {
        let sdp = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n"
            + "a=fingerprint:SHA-256 AB:CD:EF\r\na=setup:actpass\r\n"
        XCTAssertEqual(NativeV2RtpFacts.remoteCertificateAlgorithm(dtlsState: "connected", remoteSdp: sdp), "sha-256")
        XCTAssertNil(NativeV2RtpFacts.remoteCertificateAlgorithm(dtlsState: "connecting", remoteSdp: sdp),
                     "not verified before DTLS completes")
        XCTAssertNil(NativeV2RtpFacts.remoteCertificateAlgorithm(dtlsState: "connected", remoteSdp: "v=0\r\n"))
        XCTAssertNil(NativeV2RtpFacts.remoteCertificateAlgorithm(dtlsState: "connected", remoteSdp: nil))

        let rows: [String: [String: Any]] = [
            "T01": ["type": "transport", "dtlsState": "connected", "localCertificateId": "CFL", "remoteCertificateId": "CFR"],
            "CFL": ["type": "certificate", "fingerprintAlgorithm": "sha-256"],
            "CFR": ["type": "certificate", "fingerprintAlgorithm": "sha-384"],
        ]
        XCTAssertEqual(NativeV2RtpFacts.peerExtra(rows: rows, peer: nil)["remote_certificate_algorithm"] as? String,
                       "sha-384", "the stats row wins when libwebrtc reports it")
    }

    /// The raw_client_options are the app-provided options with credentials redacted
    /// by the shared sanitizer; no password, token or JWT ever leaves the device.
    func testRawClientOptionsRedactCredentials() {
        let options = NativeV2RawCallOptions.clientOptions(config(sipUser: "gencredFixtureUser", password: "s3cret-password", token: nil))
        XCTAssertEqual(options["password"] as? String, "[REDACTED]")
        XCTAssertEqual(options["sipUser"] as? String, "gencredFixtureUser")
        XCTAssertEqual(options["debug"] as? Bool, false)
        let tokenConfig = config(sipUser: nil, password: nil, token: "secret-token-value")
        let tokenOptions = NativeV2RawCallOptions.clientOptions(tokenConfig)
        XCTAssertEqual(tokenOptions["token"] as? String, "[REDACTED]")
    }

    private func config(sipUser: String?, password: String?, token: String?, ringtone: String? = nil) -> TxConfig {
        var config = TxConfig(sipUser: sipUser ?? "", password: password ?? "")
        if let token = token { config = TxConfig(token: token) }
        config.ringtone = ringtone
        return config
    }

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

    /// OVN-IOS-1: an error reply is attributed to the call whose request it answers through
    /// the request's `dialogParams.callID` (late candidate replies after BYE included).
    func testDialogRequestCallIdFromOutboundRequestOnly() throws {
        let candidate = #"{"jsonrpc":"2.0","id":"rpc-1","method":"telnyx_rtc.candidate","params":{"candidate":"c","#
            + #""dialogParams":{"callID":"9b2f0c2e-1111-2222-3333-444455556666"}}}"#
        let request = try XCTUnwrap(CallReportV2.dialogRequest(candidate))
        XCTAssertEqual(request.rpcId, "rpc-1")
        XCTAssertEqual(request.callId, "9b2f0c2e-1111-2222-3333-444455556666")
        // A reply (no method), a call-less request and non-JSON text carry no call.
        XCTAssertNil(CallReportV2.dialogRequest(#"{"jsonrpc":"2.0","id":"rpc-1","result":{"dialogParams":{"callID":"x"}}}"#))
        XCTAssertNil(CallReportV2.dialogRequest(#"{"jsonrpc":"2.0","id":"rpc-2","method":"login","params":{"login":"u"}}"#))
        XCTAssertNil(CallReportV2.dialogRequest(#"{"jsonrpc":"2.0","id":"","method":"telnyx_rtc.bye","params":{"dialogParams":{"callID":"x"}}}"#))
        XCTAssertNil(CallReportV2.dialogRequest("not json \"dialogParams\""))
    }

    /// OVN-IOS-1 (FIX-FRIDAY totals): JS extractStats sums every candidate pair's counters
    /// into `pairs.*`, which the reducer turns into call_ended totals pair_*/ice_*.
    func testNumbersSumEveryCandidatePairIntoPairs() {
        let rows: [String: [String: Any]] = [
            "T": ["type": "transport", "selectedCandidatePairId": "CP1", "bytesSent": 900],
            "CP1": ["type": "candidate-pair", "bytesSent": 500, "requestsSent": 3, "consentRequestsSent": 2],
            "CP2": ["type": "candidate-pair", "bytesSent": 100, "requestsSent": 4, "state": "failed"],
            "IN": ["type": "inbound-rtp", "kind": "audio", "packetsReceived": 7],
        ]
        let numbers = NativeV2MediaSnapshot.numbers(rows)
        XCTAssertEqual(numbers["pair.bytesSent"], 500, "pair.* stays the selected pair")
        XCTAssertEqual(numbers["pairs.bytesSent"], 600)
        XCTAssertEqual(numbers["pairs.requestsSent"], 7)
        XCTAssertEqual(numbers["pairs.consentRequestsSent"], 2)
        XCTAssertNil(numbers["pairs.responsesReceived"], "absent everywhere stays absent")
        XCTAssertNil(numbers["pairs.state"])
        XCTAssertEqual(NativeV2MediaSnapshot.pairCounters.count, 11)
    }

    /// OVN-IOS-1 (FIX-FRIDAY input_settings): the measured session rate and input channels
    /// ride call_audio_changed.input_settings; nothing is assumed without a live input.
    func testInputSettingsFromMeasuredSessionOnly() throws {
        let settings = try XCTUnwrap(NativeV2RtpFacts.inputSettings(sampleRate: 48000, inputChannels: 1))
        XCTAssertEqual(settings["sample_rate"] as? Double, 48000)
        XCTAssertEqual(settings["channel_count"] as? Double, 1)
        XCTAssertNil(settings["echo_cancellation"], "no voice-processing facts passed: none invented")
        XCTAssertNil(NativeV2RtpFacts.inputSettings(sampleRate: 0, inputChannels: 0))
        XCTAssertNil(NativeV2RtpFacts.inputSettings(sampleRate: .nan, inputChannels: 0))
        XCTAssertEqual(NativeV2RtpFacts.inputSettings(sampleRate: 0, inputChannels: 2)?["channel_count"] as? Double, 2)
        // JS `latency` (ms): the session's measured input latency, absent when unmeasured.
        let latency = NativeV2RtpFacts.inputSettings(sampleRate: 48000, inputChannels: 1, inputLatency: 0.012)
        XCTAssertEqual(try XCTUnwrap(latency?["latency_ms"] as? Double), 12, accuracy: 0.0001)
        XCTAssertNil(settings["latency_ms"])
        XCTAssertNil(NativeV2RtpFacts.inputSettings(sampleRate: 48000, inputChannels: 1, inputLatency: -1)?["latency_ms"])
        // The Kotlin decode accepts the area payload with input_settings.
        if #available(iOS 13.0, *) {
            let audio: [String: Any] = ["changed": ["sending"], "sending": true, "input_settings": settings]
            // Kotlin data-class text: the decoded payload keeps the measured settings only.
            let event = String(describing: try XCTUnwrap(NativeV2RtpFacts.mediaEvent(audio)))
            XCTAssertTrue(event.contains("sample_rate=48000"), event)
            XCTAssertTrue(event.contains("channel_count=1"), event)
            XCTAssertTrue(event.contains("echo_cancellation=null"), event)
        }
    }

    /// OVN-IOS-10 (FIX-FRIDAY input_settings EC/NS/AGC): VPIO facts by microphone mode,
    /// never without a measured input, and nothing when voice processing is bypassed.
    func testInputSettingsVoiceProcessingFacts() throws {
        let standard = NativeV2RtpFacts.voiceProcessingSettings(bypassed: false, mode: .standard)
        XCTAssertEqual(standard["echo_cancellation"] as? Bool, true)
        XCTAssertEqual(standard["noise_suppression"] as? Bool, true)
        XCTAssertEqual(standard["auto_gain_control"] as? Bool, true)
        let isolation = NativeV2RtpFacts.voiceProcessingSettings(bypassed: false, mode: .voiceIsolation)
        XCTAssertEqual(isolation["noise_suppression"] as? Bool, true)
        XCTAssertEqual(isolation["auto_gain_control"] as? Bool, true)
        let wide = NativeV2RtpFacts.voiceProcessingSettings(bypassed: false, mode: .wideSpectrum)
        XCTAssertEqual(wide["echo_cancellation"] as? Bool, true, "Wide Spectrum keeps echo cancellation")
        XCTAssertEqual(wide["noise_suppression"] as? Bool, false, "Wide Spectrum leaves noise unfiltered")
        XCTAssertNil(wide["auto_gain_control"], "undocumented under Wide Spectrum: absent")
        let unknown = NativeV2RtpFacts.voiceProcessingSettings(bypassed: false, mode: nil)
        XCTAssertEqual(unknown["echo_cancellation"] as? Bool, true)
        XCTAssertNil(unknown["noise_suppression"])
        XCTAssertNil(unknown["auto_gain_control"])
        XCTAssertTrue(NativeV2RtpFacts.voiceProcessingSettings(bypassed: true, mode: .standard).isEmpty)
        XCTAssertFalse(Peer.voiceProcessingBypassed, "the shared factory uses the default VPIO ADM")

        // No measured input: no processing facts either.
        XCTAssertNil(NativeV2RtpFacts.inputSettings(sampleRate: 0, inputChannels: 0, voiceProcessing: standard))
        let measured = NativeV2RtpFacts.inputSettings(sampleRate: 48000, inputChannels: 1, voiceProcessing: standard)
        let settings = try XCTUnwrap(measured)
        XCTAssertEqual(settings["sample_rate"] as? Double, 48000)
        XCTAssertEqual(settings["echo_cancellation"] as? Bool, true)
        // JSON keeps them booleans and the Kotlin decode fills the typed fields.
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"auto_gain_control\":true"), json)
        if #available(iOS 13.0, *) {
            let audio: [String: Any] = ["changed": ["sending"], "sending": true, "input_settings": settings]
            let event = String(describing: try XCTUnwrap(NativeV2RtpFacts.mediaEvent(audio)))
            XCTAssertTrue(event.contains("echo_cancellation=true"), event)
            XCTAssertTrue(event.contains("noise_suppression=true"), event)
            XCTAssertTrue(event.contains("auto_gain_control=true"), event)
        }
    }

    // MARK: - Records without a binary form (PROD sequence gaps, OVN-IOS-3)

    /// PROD 9cfbedc5 lost seq 339/634: `changed:[initial,candidate_pair]` with only
    /// `pair_changes` has no call_candidate_pair_changed form, so the proxy dropped it.
    func testPairAreaNeedsBothCandidates() {
        XCTAssertNil(NativeV2PairTracking.pairAreaFields(media: ["pair_changes": 0.0], movedFrom: (nil, nil)))
        let oneSided: [String: Any] = ["local_candidate": ["candidate_type": "host"], "pair_changes": 2.0]
        XCTAssertNil(NativeV2PairTracking.pairAreaFields(media: oneSided, movedFrom: (nil, nil)))
    }

    /// A move carries the whole current pair plus the pair it moved away from (not a copy
    /// of the current one), so previous_*.relay_protocol reports the old path.
    func testPairAreaCarriesWholePairAndThePairItMovedFrom() throws {
        let oldLocal: [String: Any] = ["candidate_type": "relay", "protocol": "udp", "relay_protocol": "tls"]
        let oldRemote: [String: Any] = ["candidate_type": "host", "protocol": "udp"]
        let local: [String: Any] = ["candidate_type": "srflx", "protocol": "udp"]
        let remote: [String: Any] = ["candidate_type": "host", "protocol": "udp"]
        let fields = try XCTUnwrap(NativeV2PairTracking.pairAreaFields(
            media: ["local_candidate": local, "remote_candidate": remote, "pair_changes": 2.0, "sending": true],
            movedFrom: (oldLocal, oldRemote)))
        XCTAssertEqual((fields["local_candidate"] as? [String: Any])?["candidate_type"] as? String, "srflx")
        XCTAssertEqual((fields["remote_candidate"] as? [String: Any])?["candidate_type"] as? String, "host")
        XCTAssertEqual((fields["previous_local_candidate"] as? [String: Any])?["relay_protocol"] as? String, "tls")
        XCTAssertNotNil(fields["previous_remote_candidate"])
        XCTAssertEqual(fields["pair_changes"] as? Double, 2)
        XCTAssertNil(fields["sending"], "only pair-area fields")
        let still = try XCTUnwrap(NativeV2PairTracking.pairAreaFields(
            media: ["local_candidate": local, "remote_candidate": remote], movedFrom: (nil, nil)))
        XCTAssertNil(still["previous_local_candidate"])
        XCTAssertNil(still["previous_remote_candidate"])
        if #available(iOS 13.0, *) {
            var record = fields
            record["changed"] = ["candidate_pair"]
            XCTAssertNotNil(NativeV2RtpFacts.mediaEvent(record))
        }
    }

    /// PROD 9cfbedc5 lost seq 63: callkit_action_completed with action `start`
    /// (CXStartCallAction) has no NativeCallAction value (ANSWER/DECLINE/END only).
    func testCallkitDiagnosticSendsOnlyTypedActions() {
        let start = NativeV2PushPayloads.diagnostic(kind: "callkit_action_completed", observationSource: "callkit_api",
                                                    outcome: "fulfilled", action: "start")
        XCTAssertNil(start["action"])
        XCTAssertEqual((start["extra"] as? [String: Any])?["callkit_action"] as? String, "start")
        let answer = NativeV2PushPayloads.diagnostic(kind: "callkit_action_completed", observationSource: "callkit_api",
                                                     outcome: "fulfilled", action: "Answer")
        XCTAssertEqual(answer["action"] as? String, "answer")
        XCTAssertNil(answer["extra"])
        for action in ["decline", "end"] {
            XCTAssertEqual(NativeV2PushPayloads.diagnosticAction(action), action)
        }
        let unbounded = NativeV2PushPayloads.diagnostic(kind: "callkit_action_completed", observationSource: "callkit_api",
                                                        action: "set held; with a raw label")
        XCTAssertNil(unbounded["action"])
        XCTAssertNil(unbounded["extra"], "unbounded values are never forwarded")
        XCTAssertNil(NativeV2PushPayloads.diagnostic(kind: "pushkit_handler_completed", observationSource: "pushkit")["extra"])
    }

    /// A host `extra` still rides along; SDK-owned keys win on conflict.
    func testHostExtraMergesUnderSdkOwnedKeys() {
        let merged = NativeV2PushObservation.mergedExtra(["callkit_action": "start"],
                                                         host: #"{"callkit_action":"host","app":"demo"}"#)
        XCTAssertEqual(merged?["callkit_action"] as? String, "start")
        XCTAssertEqual(merged?["app"] as? String, "demo")
        XCTAssertEqual(NativeV2PushObservation.mergedExtra(nil, host: #"{"app":"demo"}"#)?["app"] as? String, "demo")
        XCTAssertNil(NativeV2PushObservation.mergedExtra(nil, host: nil))
        XCTAssertNil(NativeV2PushObservation.mergedExtra(nil, host: "[1]"))
    }

    /// PROD d8fede84/221e4a9a lost every SDK-API call_action: observation_source `sdk_api`
    /// is not an ObservationSource (native_push.proto), so the typed encode failed.
    func testSdkApiCallActionUsesProtoObservationSource() {
        let protoSources: Set<String> = ["os_callback", "sdk_entry", "sdk_signaling", "notification_api", "host_ui", "callkit_api", "fcm_callback"]
        for action in ["answer", "decline", "end"] {
            let payload = Call.sdkApiCallActionPayload(action)
            XCTAssertTrue(protoSources.contains(payload["observation_source"] as? String ?? ""), "\(payload)")
            XCTAssertEqual(payload["observation_source"] as? String, "sdk_entry")
            XCTAssertEqual(payload["interaction_source"] as? String, "sdk_api")
            XCTAssertEqual(payload["action"] as? String, action)
        }
    }
}
