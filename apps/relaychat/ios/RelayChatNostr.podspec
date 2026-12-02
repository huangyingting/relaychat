Pod::Spec.new do |s|
  s.name             = 'RelayChatNostr'
  s.version          = '0.2.0'
  s.summary          = 'RelayChat Rust sovereign multi-plane native engine'
  s.homepage         = 'https://relaychat.io'
  s.license          = { :type => 'MIT' }
  s.author           = { 'RelayChat' => 'dev@relaychat.io' }
  s.source           = { :path => '.' }
  s.ios.deployment_target = '15.0'
  s.frameworks = 'Security', 'SystemConfiguration'
  s.vendored_frameworks = 'Frameworks/RelayChatNostr.xcframework'
  s.pod_target_xcconfig = {
    'OTHER_LDFLAGS' => '-all_load'
  }
end
