//
//  TelnyxWebRTCTypeAliases.swift
//  TelnyxRTC
//
//  Copyright © 2026 Telnyx LLC. All rights reserved.
//

import TelnyxWebRTC

// Telnyx's WebRTC build prefixes its Objective-C classes with `TNX` so it cannot
// collide with another WebRTC framework in the same app. These aliases keep the
// SDK's existing `RTC*` names, including the public API, source compatible.
public typealias RTCAudioSession = TNXRTCAudioSession
public typealias RTCAudioSessionConfiguration = TNXRTCAudioSessionConfiguration
public typealias RTCAudioTrack = TNXRTCAudioTrack
public typealias RTCCameraVideoCapturer = TNXRTCCameraVideoCapturer
public typealias RTCConfiguration = TNXRTCConfiguration
public typealias RTCDataChannel = TNXRTCDataChannel
public typealias RTCDefaultVideoDecoderFactory = TNXRTCDefaultVideoDecoderFactory
public typealias RTCDefaultVideoEncoderFactory = TNXRTCDefaultVideoEncoderFactory
public typealias RTCFileVideoCapturer = TNXRTCFileVideoCapturer
public typealias RTCIceCandidate = TNXRTCIceCandidate
public typealias RTCIceCandidateErrorEvent = TNXRTCIceCandidateErrorEvent
public typealias RTCIceServer = TNXRTCIceServer
public typealias RTCMediaConstraints = TNXRTCMediaConstraints
public typealias RTCMediaStream = TNXRTCMediaStream
public typealias RTCMediaStreamTrack = TNXRTCMediaStreamTrack
public typealias RTCPeerConnection = TNXRTCPeerConnection
public typealias RTCPeerConnectionDelegate = TNXRTCPeerConnectionDelegate
public typealias RTCPeerConnectionFactory = TNXRTCPeerConnectionFactory
public typealias RTCRtpCodecCapability = TNXRTCRtpCodecCapability
public typealias RTCSessionDescription = TNXRTCSessionDescription
public typealias RTCStatistics = TNXRTCStatistics
public typealias RTCStatisticsReport = TNXRTCStatisticsReport
public typealias RTCVideoCapturer = TNXRTCVideoCapturer
public typealias RTCVideoTrack = TNXRTCVideoTrack

// Internal only: unified-plan RTP types used by Call Report V2 and the
// first-remote-track timing. Not part of the public API.
typealias RTCRtpCapabilities = TNXRTCRtpCapabilities
typealias RTCRtpCodecParameters = TNXRTCRtpCodecParameters
typealias RTCRtpParameters = TNXRTCRtpParameters
typealias RTCRtpReceiver = TNXRTCRtpReceiver
typealias RTCRtpTransceiver = TNXRTCRtpTransceiver
