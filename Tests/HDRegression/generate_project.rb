#!/usr/bin/env ruby
# Generates an isolated test-only Xcode project; never writes to the application project.
require 'fileutils'
require 'optparse'
require 'securerandom'
require 'xcodeproj'

repo = File.expand_path('../..', __dir__)
output = File.expand_path('../../../verification/HDRegression', __dir__)
openssl = ENV['OPENSSL_SIMULATOR_LIB_DIR']
OptionParser.new do |opts|
  opts.banner = 'Usage: ruby Tests/HDRegression/generate_project.rb [--output DIR] [--openssl-lib-dir DIR]'
  opts.on('--output DIR', 'Generated standalone project directory') { |value| output = File.expand_path(value) }
  opts.on('--openssl-lib-dir DIR', 'Prebuilt OpenSSL simulator archive directory') { |value| openssl = File.expand_path(value) }
end.parse!
FileUtils.mkdir_p(output)

app_project = Xcodeproj::Project.open(File.join(repo, 'bither-ios.xcodeproj'))
app_target = app_project.targets.find { |target| target.name == 'bither-ios' } or abort 'bither-ios app target not found'
pods_project_path = File.join(repo, 'Pods', 'Pods.xcodeproj')
pods_xcconfig = File.join(repo, 'Pods', 'Target Support Files', 'Pods-bither-ios', 'Pods-bither-ios.debug.xcconfig')
project = Xcodeproj::Project.new(File.join(output, 'HDRegression.xcodeproj'))
project.define_singleton_method(:generate_uuid) do
  loop do
    candidate = SecureRandom.hex(12).upcase
    next if uuids.include?(candidate)
    generated_uuids << candidate
    break candidate
  end
end
project.root_object.attributes['LastUpgradeCheck'] = '2700'
project.build_configurations.each do |config|
  config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.6'
  config.build_settings['SDKROOT'] = 'iphoneos'
end
app = project.new_target(:application, 'HDRegressionHost', :ios, '15.6')
tests = project.new_target(:unit_test_bundle, 'HDRegressionTests', :ios, '15.6')
[app, tests].each do |target|
  target.build_configurations.each do |config|
    settings = config.build_settings
    settings['PRODUCT_BUNDLE_IDENTIFIER'] = target == app ? 'org.bither.HDRegressionHost' : 'org.bither.HDRegressionTests'
    settings['GENERATE_INFOPLIST_FILE'] = 'YES'
    settings['TARGETED_DEVICE_FAMILY'] = '1'
    settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.6'
    settings['PODS_ROOT'] = File.join(repo, 'Pods')
    settings['CLANG_ENABLE_OBJC_ARC'] = 'YES'
    settings['GCC_PRECOMPILE_PREFIX_HEADER'] = 'YES'
    settings['GCC_PREFIX_HEADER'] = File.join(repo, 'bither-ios/bither-ios-Prefix.pch')
    settings['USER_HEADER_SEARCH_PATHS'] = "#{File.join(repo, 'bither-ios')}/**"
    settings['HEADER_SEARCH_PATHS'] = "$(inherited) \"#{File.join(repo, 'Pods/Bitheri/Bitheri')}\" \"#{File.join(repo, 'bither-ios')}\" \"#{File.join(repo, 'bither-ios/**')}\""
    settings['SWIFT_VERSION'] = '5.0'
    settings['CODE_SIGNING_ALLOWED'] = 'NO'
    settings['ONLY_ACTIVE_ARCH'] = 'YES'
    settings['ARCHS'] = 'arm64'
  end
end
app.build_configurations.each do |config|
  config.build_settings['INFOPLIST_KEY_UILaunchScreen_Generation'] = 'YES'
  config.build_settings['INFOPLIST_KEY_UIApplicationSceneManifest_Generation'] = 'NO'
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
end
tests.build_configurations.each do |config|
  settings = config.build_settings
  settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'org.bither.HDRegressionTests'
  settings['TEST_HOST'] = '$(BUILT_PRODUCTS_DIR)/HDRegressionHost.app/HDRegressionHost'
  settings['BUNDLE_LOADER'] = '$(TEST_HOST)'
  settings['GENERATE_INFOPLIST_FILE'] = 'YES'
  settings['INFOPLIST_KEY_BundlePrincipalClass'] = '$(PRODUCT_MODULE_NAME).HDRegressionTests'
  settings['HEADER_SEARCH_PATHS'] = "$(inherited) \"#{File.join(repo, 'Pods/Bitheri/Bitheri')}\" \"#{File.join(repo, 'bither-ios')}\" \"#{File.join(repo, 'bither-ios/**')}\""
end

# Link exact source references already selected for the production application target, excluding its real entry point.
seen = {}
app_target.source_build_phase.files_references.compact.each do |ref|
  next unless ref.path&.end_with?('.m', '.mm')
  path = ref.real_path.to_s
  next if path.end_with?('/main.m') || !File.file?(path) || seen[path]
  seen[path] = true
  file = project.new_file(path)
  build_file = app.source_build_phase.add_file_reference(file)
  original_build_file = app_target.source_build_phase.files.find { |entry| entry.file_ref == ref }
  build_file.settings = original_build_file.settings.dup if original_build_file&.settings
end

# Inert host: UIApplicationMain runs this delegate, never the production AppDelegate.
host_file = File.join(__dir__, 'HDRegressionHost.m')
host_ref = project.new_file(host_file)
app.source_build_phase.add_file_reference(host_ref)
app.build_configurations.each { |config| config.build_settings['INFOPLIST_FILE'] = File.join(__dir__, 'HDRegression-Info.plist') }
# The standalone host plist is consumed as INFOPLIST_FILE, not copied as a resource.

tests.add_dependency(app)

# Compile and link only this regression suite.
test_file = File.join(__dir__, 'BitherHDAccountPublicKeyTests.m')
tests.source_build_phase.add_file_reference(project.new_file(test_file))
tests.build_configurations.each do |config|
  config.build_settings['HEADER_SEARCH_PATHS'] = "$(inherited) \"#{File.join(repo, 'Pods/Bitheri/Bitheri')}\" \"#{File.join(repo, 'bither-ios')}\" \"#{File.join(repo, 'bither-ios/**')}\""
  config.build_settings['OTHER_LDFLAGS'] = '$(inherited) -ObjC'
  config.build_settings['FRAMEWORK_SEARCH_PATHS'] = '$(inherited)'
end

if File.directory?(pods_project_path)
  pods_ref = project.new_file(pods_project_path)
  product_group = project.new_group('Products')
  project.root_object.project_references << Xcodeproj::Project::ObjectDictionary.new(
    project.root_object.class.references_by_keys_attributes.find { |attribute| attribute.name == :project_references }, project.root_object
  ).tap { |reference| reference[:project_ref] = pods_ref; reference[:product_group] = product_group }
  pods_native = Xcodeproj::Project.open(pods_project_path)
  pods_native.targets.each do |pod_target|
    next unless pod_target.name == 'Pods-bither-ios' && pod_target.product_reference
    app.add_dependency(pod_target)
    tests.add_dependency(pod_target)
    [app, tests].each do |target|
      target.frameworks_build_phase.add_file_reference(pod_target.product_reference, true)
    end
  end
end
if File.file?(pods_xcconfig)
  app.build_configurations.each do |config|
    config.base_configuration_reference = project.new_file(pods_xcconfig)
    config.base_configuration_reference.source_tree = '<absolute>'
  end
  tests.build_configurations.each do |config|
    config.base_configuration_reference = project.new_file(pods_xcconfig)
    config.base_configuration_reference.source_tree = '<absolute>'
  end
end
# Keep custom simulator OpenSSL ahead of the pod's device-only archive.
if openssl
  [app, tests].each do |target|
    target.build_configurations.each do |config|
      config.build_settings['LIBRARY_SEARCH_PATHS'] = "\"#{openssl}\" $(inherited)"
      config.build_settings['OTHER_LDFLAGS'] = '$(inherited) -ObjC'
    end
  end
end
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(app)
scheme.add_build_target(tests)
scheme.set_launch_target(app)
scheme.add_test_target(tests)
scheme.save_as(project.path, 'HDRegression', shared: true)
project.save
puts "Generated #{project.path}"
puts "OpenSSL simulator override: #{openssl}" if openssl
