Pod::Spec.new do |s|
  s.name             = 'FireKit'
  s.version          = '1.0.0'
  s.summary          = 'Discover a screen and launch a companion package.'
  s.description      = 'Discovers a screen on the local network, checks whether a companion package is present, and posts a launch link when it is.'
  s.homepage         = 'https://github.com/liujianning/FireKit'
  s.license          = { :type => 'MIT' }
  s.author           = { 'liujianning' => 'liujianning@users.noreply.github.com' }
  s.source           = { :git => 'https://github.com/liujianning/FireKit.git', :tag => s.version }

  s.ios.deployment_target = '16.0'
  s.requires_arc     = true

  s.source_files         = '*.{h,m}'
  s.public_header_files  = '*.h'

  s.vendored_frameworks = 'Frameworks/AmazonFling.framework', 'Frameworks/Bolts.framework'
  s.frameworks = 'Foundation', 'CFNetwork', 'Security', 'SystemConfiguration', 'AdSupport'
  s.libraries = 'c++'
end
