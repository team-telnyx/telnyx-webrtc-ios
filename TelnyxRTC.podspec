
Pod::Spec.new do |spec|

  spec.name = "TelnyxRTC"
  spec.version = "4.2.4"
  spec.summary = "Enable Telnyx real-time communication services on iOS."
  spec.description = "The Telnyx iOS WebRTC Client SDK provides all the functionality you need to start making voice calls from an iPhone."
  spec.homepage = "https://github.com/team-telnyx/telnyx-webrtc-ios"
  spec.license = { :type => "MIT", :file => "LICENSE" }
  spec.author = { "Telnyx LLC" => "mobile.app.eng.chapter@telnyx.com" }
  spec.source = { :git => "https://github.com/team-telnyx/telnyx-webrtc-ios.git", :tag => "#{spec.version}" }

  spec.platform = :ios, "12.0"
  spec.swift_version = "5.0"

  # Call Report V2 runs on the shared Kotlin runtime. The published
  # TelnyxSharedModule 0.2.8 is the default dependency (Trunk is read-only, so the
  # app's Podfile pins its podspec from the release tag); TELNYX_KMP_LOCAL=1 opts
  # a development checkout into a locally built XCFramework instead.
  if ENV['TELNYX_KMP_LOCAL'] == '1'
    spec.vendored_frameworks = 'LocalArtifacts/TelnyxSharedModule.xcframework'
  else
    spec.dependency  "TelnyxSharedModule", "0.2.8"
  end
  spec.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => '$(inherited) TELNYX_CALL_REPORT_V2' }

  spec.source_files = "TelnyxRTC", "TelnyxRTC/**/*.{h,m,swift}"
  spec.exclude_files = "TelnyxRTC/Exclude"
  spec.resource_bundles = {"TelnyxRTC" => ["TelnyxRTC/PrivacyInfo.xcprivacy"]}

  spec.dependency  "Starscream", "~> 4.0.8"
  spec.dependency  "WebRTC-lib", "~> 150.0.0"
end
