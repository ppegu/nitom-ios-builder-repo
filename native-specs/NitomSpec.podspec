Pod::Spec.new do |s|
  s.name = 'NitomSpec'
  s.version = '0.0.1'
  s.summary = 'Generated Nitom native module interfaces (no app JavaScript sources)'
  s.homepage = 'https://github.com/ppegu/nitom-ios-builder-repo'
  s.license = { :type => 'Proprietary' }
  s.author = 'Nitom'
  s.source = { :git => 'https://github.com/ppegu/nitom-ios-builder-repo.git' }
  s.platforms = { :ios => min_ios_version_supported }
  s.source_files = 'generated/**/*.{h,m,mm,cpp}'
  s.header_mappings_dir = 'generated'
  install_modules_dependencies(s)
end
