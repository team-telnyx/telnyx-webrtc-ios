//
//  PeerConnectionTests.swift
//  TelnyxRTCTests
//
//  Created by Guillermo Battistel on 19/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import XCTest
import WebRTC
@testable import TelnyxRTC

class PeerConnectionTests: XCTestCase {
    private var peerConnection: Peer?

    override func setUpWithError() throws {
        print("PeerConnectionTests:: setUpWithError")
        //Setup the SDK
        let config = InternalConfig.default
        self.peerConnection = Peer(iceServers: config.prodWebRTCIceServers)
    }

    override func tearDownWithError() throws {
        print("PeerConnectionTests:: tearDownWithError")
        self.peerConnection?.connection?.close()
        self.peerConnection = nil
    }

    /**
     Test peer initialization. We are checkin if Peer is fully configured
     */
    func testPeerInit() {
        //Check if connection was created
        XCTAssertNotNil(self.peerConnection?.connection)

        //Check valid semantics
        // The sdk currently only supports audio
        let semantics = self.peerConnection?.connection?.configuration.sdpSemantics
        XCTAssertEqual(semantics, .unifiedPlan) //Currently we support planB for video calls.
                                          //Unified plan for video calls is currently not supported from the backend.

        //Check valid audio sender
        let audio = self.peerConnection?.connection?.senders
            .compactMap { return $0.track as? RTCAudioTrack }.first // Search for Audio track
        XCTAssertNotNil(audio)
    }

    func testPeerConnectionStateCallbackForwardsFailure() {
        var receivedState: RTCPeerConnectionState?
        self.peerConnection?.onPeerConnectionStateChange = { state in
            receivedState = state
        }

        guard let peerConnection = self.peerConnection,
              let connection = peerConnection.connection else {
            return XCTFail("Expected peer connection")
        }

        peerConnection.peerConnection(connection, didChange: RTCPeerConnectionState.failed)

        XCTAssertEqual(receivedState, .failed)
    }

    /**
     Test offer creation.
     - We should get an SDP if everythigng is correctly setup
     - Wait until ICE negotiation finishes onICECandidate should be called after that
     */
    func testCreateOffer() {
        //SDP should be nil when creating the first offer
        let sdpPreviousNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNil(sdpPreviousNegotiation)
        self.peerConnection?.offer(completion: { (sdp, error)  in

            if let error = error {
                print("Error creating the offer: \(error)")
                return
            }

            guard let sdp = sdp else {
                return
            }
            print("Error creating the offer: \(sdp)")
        })

        // Creating an offer takes a short time, lets wait a few seconds for it.
        sleep(5)
        //SDP should contain ICE Candidates. At least one is required to start calling
        let sdpAfterNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNotNil(sdpAfterNegotiation)
        XCTAssertTrue(sdpAfterNegotiation?.sdp.contains("ice-") ?? false)
    }

    /**
     Test Peer create answer after receiving a remote SDP
     - Set the remote description.
     - Create the answer and wait for the local SDP after the ICE negotiation
     */
    func testCreateAnwser() {
        // Create SDP from file.
        let remoteDescription = RTCSessionDescription(type: .offer, sdp: TestConstants.REMOTE_SDP)

        //Set the incoming remote SDP
        self.peerConnection?.connection?.setRemoteDescription(remoteDescription, completionHandler: { (error) in
            guard let error = error else {
                return
            }
            print("Error setting remote description: \(error)")
        })

        //Answer the call
        self.peerConnection?.answer(callLegId: "",completion: { (sdp, error)  in

            if let error = error {
                print("Error creating the answering: \(error)")
                return
            }

            guard let sdp = sdp else {
                return
            }
            print("Answer completed >> SDP: \(sdp)")
        })

        // Creating an offer takes a short time, lets wait a few seconds for it.
        sleep(5)

        //SDP should contain ICE Candidates. At least one is required to start calling
        let sdpAfterNegotiation = self.peerConnection?.connection?.localDescription
        XCTAssertNotNil(sdpAfterNegotiation)
        XCTAssertTrue(sdpAfterNegotiation?.sdp.contains("ice-") ?? false)
    }
}

/// Regression tests for the WebRTC type extensions used by the call report and
/// the stats reporter.
class WebRTCExtensionsTests: XCTestCase {

    private func makeCandidate(sdp: String) -> RTCIceCandidate {
        return RTCIceCandidate(sdp: sdp, sdpMLineIndex: 0, sdpMid: "audio")
    }

    /// The `ufrag` of a candidate is made of ICE characters, so a value that
    /// contains `+` or `/` must be reported in full instead of being truncated.
    func testIceCandidateUfragKeepsTheFullIceCharacterSet() {
        let candidate = makeCandidate(
            sdp: "candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host generation 0 ufrag aB+/cD network-cost 999"
        )

        XCTAssertEqual(
            candidate.telnyx_stats_extractUfrag(),
            "aB+/cD",
            "The ufrag must not be truncated at '+' or '/'."
        )
    }

    /// Alphanumeric values keep the behavior that was already supported.
    func testIceCandidateUfragWithAlphanumericValueIsUnchanged() {
        let candidate = makeCandidate(
            sdp: "candidate:4279963309 1 udp 41820415 64.16.248.202 54368 typ relay generation 0 ufrag GhhH"
        )

        XCTAssertEqual(candidate.telnyx_stats_extractUfrag(), "GhhH")
    }

    /// A candidate without credentials must report the missing value as `nil`.
    func testIceCandidateWithoutUfragReturnsNil() {
        let candidate = makeCandidate(
            sdp: "candidate:1 1 udp 2122260223 192.0.2.10 50000 typ host generation 0"
        )

        XCTAssertNil(candidate.telnyx_stats_extractUfrag())
    }

    /// Signaling states are reported with the names defined by the WebRTC
    /// specification, so they can be compared with `signalingState`.
    func testSignalingStateUsesTheStandardWebRTCNames() {
        XCTAssertEqual(RTCSignalingState.stable.telnyx_to_string(), "stable")
        XCTAssertEqual(RTCSignalingState.haveLocalOffer.telnyx_to_string(), "have-local-offer")
        XCTAssertEqual(RTCSignalingState.haveLocalPrAnswer.telnyx_to_string(), "have-local-pranswer")
        XCTAssertEqual(RTCSignalingState.haveRemoteOffer.telnyx_to_string(), "have-remote-offer")
        XCTAssertEqual(RTCSignalingState.haveRemotePrAnswer.telnyx_to_string(), "have-remote-pranswer")
        XCTAssertEqual(RTCSignalingState.closed.telnyx_to_string(), "closed")
    }
}
