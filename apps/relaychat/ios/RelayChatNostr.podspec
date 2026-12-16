Pod::Spec.new do |s|
  s.name             = 'RelayChatNostr'
  s.version          = '0.2.1'
  s.summary          = 'RelayChat Rust sovereign multi-plane native engine'
  s.homepage         = 'https://relaychat.io'
  s.license          = { :type => 'Proprietary', :text => 'Proprietary License — Copyright (c) 2026 huangyingting. All rights reserved.' }
  s.author           = { 'RelayChat' => 'dev@relaychat.io' }
  s.source           = { :path => '.' }
  s.ios.deployment_target = '15.0'
  s.frameworks = 'Security', 'SystemConfiguration'
  s.vendored_frameworks = 'Frameworks/RelayChatNostr.xcframework'
end
