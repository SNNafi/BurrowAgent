Pod::Spec.new do |s|
  s.name             = "BurrowAgent"
  s.version          = "1.0.0"
  s.summary          = "In-app debug agent for Burrow — full file access to your app's container from your Mac."
  s.description      = <<-DESC
    BurrowAgent lets the Burrow macOS app delete, move, create, atomically
    replace, and live-watch files inside your iOS app's data container on a
    physical device — the Simulator-style debugging experience on real
    hardware. Driven over a file-based mailbox with Darwin-notification
    doorbells; command paths are validated and confined to the container;
    only public API is used. The agent compiles to a no-op outside DEBUG
    builds, so nothing ships to the App Store.
  DESC
  s.homepage         = "https://github.com/SNNafi/BurrowAgent"
  s.license          = { :type => "MIT", :file => "LICENSE" }
  s.author           = { "Shahriar Nasim Nafi" => "shahriarnasim.nafi@gmail.com" }
  s.source           = { :git => "https://github.com/SNNafi/BurrowAgent.git", :tag => s.version.to_s }

  s.swift_versions   = ["5.5"]
  s.ios.deployment_target = "15.0"

  # Both SPM targets compile into the single pod module; the sources use
  # `#if canImport(BurrowAgentProtocol)` so the cross-module import only
  # applies under SPM.
  s.source_files     = "Sources/**/*.swift"

  s.frameworks       = "Foundation"
end
