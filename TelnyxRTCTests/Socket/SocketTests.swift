//
//  SocketTests.swift
//  TelnyxRTCTests
//
//  Created by Guillermo Battistel on 17/03/2021.
//  Copyright © 2021 Telnyx LLC. All rights reserved.
//

import XCTest
import Starscream
@testable import TelnyxRTC

class SocketTests : XCTestCase, SocketDelegate {
    func onSocketDisconnected(reconnect: Bool, region: TelnyxRTC.Region?) {
        //Handle socket disconnected
        socketDisconnectedExpectation?.fulfill()
    }

    private weak var socketConnectedExpectation: XCTestExpectation!
    private weak var socketDisconnectedExpectation: XCTestExpectation!
    private weak var socketMessageExpectation: XCTestExpectation!
    private var errorResponse: [String: Any]? = nil
    
    var isPing = false

    func onSocketConnected() {
        socketConnectedExpectation?.fulfill()
    }

    func onSocketError(error: Error) {
        //TODO: find a way to force different socket errors.
    }

    func onMessageReceived(message: String) {
        //For now we are not checking the response, just if we get any response.
        let serverResponse = Message().decode(message: message)
        errorResponse = serverResponse?.serverError
        socketMessageExpectation?.fulfill()
        
        if serverResponse?.method == .PING {
            isPing = true
        }
    }

    /**
     Live socket smoke test. This depends on external signaling availability and
     credentials, so it must not make the credential-free unit lane flaky.
     */
    func disabled_testSocketBasics() {
        socketConnectedExpectation = expectation(description: "socketConnection")
        let socket = Socket()
        socket.delegate = self
        socket.setConnectionTimeout(40.0)
        socket.connect(signalingServer: InternalConfig.default.prodSignalingServer)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(socket.isConnected)

        var params = [String: Any]()
        params["my_dummy_param"] = "my_dummy_value"
        let message = Message(params, method: .ECHO)
        socketMessageExpectation = expectation(description: "socketSendMessage")
        //Need to be authenticated to receive the echo response, so we should receive an error from the server
        socket.sendMessage(message: message.encode())
        waitForExpectations(timeout: 5)

        //TODO: This should be changed when implementing an echo without login
        //waiting an error from the server.
        let code = self.errorResponse?["code"] as? Int ?? 0
        XCTAssertEqual(code, -32000) //check auth error

        socketDisconnectedExpectation = expectation(description: "socketDisconnection")
        socket.disconnect(reconnect: false)
        waitForExpectations(timeout: 5)
        XCTAssertFalse(socket.isConnected)
    }
    //MARK: - Test case for not send ping to screen
    func testSocketForwardsPingTextMessage() {
        print("VertoMessagesTest :: testSocketPing()")
        isPing = false
        socketMessageExpectation = expectation(description: "socketSendMessage")

        let socket = Socket()
        socket.delegate = self
        socket.didReceive(
            event: .text("{\"jsonrpc\":\"2.0\",\"method\":\"telnyx_rtc.ping\",\"params\":{}}"),
            client: MockWebSocketClient()
        )

        waitForExpectations(timeout: 1)

        XCTAssertTrue(isPing)
    }
}

private final class MockWebSocketClient: WebSocketClient {
    func connect() {}
    func disconnect(closeCode: UInt16) {}
    func write(string: String, completion: (() -> ())?) {}
    func write(stringData: Data, completion: (() -> ())?) {}
    func write(data: Data, completion: (() -> ())?) {}
    func write(ping: Data, completion: (() -> ())?) {}
    func write(pong: Data, completion: (() -> ())?) {}
}

final class CallReportV2WireTests: XCTestCase {
    func testLoginMetadataPreservesDeclineAndNeverUploadsAnonymousOrCaptureOnly() throws {
        let owner = CallReportV2()
        var config = TxConfig(sipUser: "fixture", password: "fixture-secret")
        config.captureCallReportsV2Only = true
        owner.configure(config, environment: "production")
        let socket = Socket(); socket.callReportV2 = owner
        for method in ["login", "anonymous_login", "telnyx_rtc.login", "telnyx_rtc.anonymous_login"] {
            let source = "{\"method\":\"\(method)\",\"params\":{\"loginParams\":{\"decline_push\":true}}}"
            let json = socket.telemetrySignalingMessage(source)
            let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let params = try XCTUnwrap(frame["params"] as? [String: Any])
            XCTAssertEqual(params["sdk_instance_id"] as? String, owner.sdkInstanceId)
            XCTAssertEqual(params["telemetry_enabled"] as? Bool, false)
            XCTAssertEqual((params["loginParams"] as? [String: Any])?["decline_push"] as? Bool, true)
        }
    }

    func testUnownedSocketLeavesSignalingUnchanged() {
        let socket = Socket()
        let source = "{\"method\":\"login\",\"params\":{}}"
        XCTAssertEqual(socket.telemetrySignalingMessage(source), source)
    }

    func testMissingNativeMediaValuesAreNotInvented() {
        XCTAssertTrue(NativeV2MediaSnapshot.fields([:]).isEmpty)
        let rows: [String: [String: Any]] = [
            "in": ["type": "inbound-rtp", "kind": "audio", "codecId": "codec"],
            "codec": ["mimeType": "audio/opus", "clockRate": 48000, "payloadType": 111],
            "transport": ["type": "transport", "dtlsState": "future-unknown"]
        ]
        let fields = NativeV2MediaSnapshot.fields(rows)
        XCTAssertNil(fields["codec_in"])
        XCTAssertNil(fields["dtls_state"])
        XCTAssertNil(fields["sending"])
    }
    func testNativeV2SourcePlayoutAndTransportNumbersPreserveAvailability() {
        let rows: [String: [String: Any]] = [
            "source": ["type": "media-source", "kind": "audio", "audioLevel": 0, "echoReturnLoss": 20],
            "play": ["type": "media-playout", "kind": "audio", "totalSamplesCount": 0, "synthesizedSamplesDuration": 0.25],
            "out": ["type": "outbound-rtp", "kind": "audio", "active": true, "targetBitrate": 32000],
            "tr": ["type": "transport", "tlsVersion": "FEFD", "selectedCandidatePairChanges": 2]
        ]
        let numbers = NativeV2MediaSnapshot.numbers(rows)
        XCTAssertEqual(numbers["src.audioLevel"], 0)
        XCTAssertEqual(numbers["play.totalSamplesCount"], 0)
        XCTAssertEqual(numbers["play.synthesizedSamplesDuration"], 0.25)
        XCTAssertEqual(numbers["tr.selectedCandidatePairChanges"], 2)
        XCTAssertNil(numbers["out.active"])
        XCTAssertNil(numbers["in.packetsReceived"])
        let fields = NativeV2MediaSnapshot.fields(rows)
        XCTAssertEqual(fields["dtls_version"] as? String, "FEFD")
        XCTAssertEqual(fields["target_bitrate_bps"] as? Double, 32000)
        XCTAssertEqual(fields["echo_return_loss_db"] as? Double, 20)
        XCTAssertNil(NativeV2MediaSnapshot.numbers([
            "source": ["type": "media-source", "kind": "audio", "audioLevel": Double.nan]
        ])["src.audioLevel"])
    }

}
