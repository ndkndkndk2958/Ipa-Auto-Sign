Pod::Spec.new do |s|
  s.name             = 'IpaSignerCore'
  s.version          = '0.1.0'
  s.summary          = 'Rust core static XCFramework for IPA Auto Sign'
  s.description      = 'Pure-Rust Apple GSA, provisioning, Mach-O signing, and idevice sideloading library.'
  s.homepage         = 'https://example.invalid'
  s.license          = { :type => 'MIT' }
  s.author           = { 'NDK' => 'dev@ndk.local' }
  s.source           = { :path => '.' }

  s.platform              = :ios, '15.0'
  s.swift_version         = '5.0'
  s.vendored_frameworks   = 'IpaSignerCore.xcframework'
  s.source_files          = 'Classes/**/*.{h,m}'
  s.public_header_files   = 'Classes/**/*.h'
  s.libraries             = 'c++', 'resolv'
  s.frameworks            = 'Security', 'SystemConfiguration'
  s.pod_target_xcconfig   = { 'DEFINES_MODULE' => 'YES' }
end
