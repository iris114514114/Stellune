require 'fileutils'
require 'xcodeproj'

root = ARGV.fetch(0)
ios = File.join(root, 'ios')
project = Xcodeproj::Project.open(File.join(ios, 'Runner.xcodeproj'))
runner = project.targets.find { |target| target.name == 'Runner' }
name = 'ConnectionActivity'
folder = File.join(ios, name)
FileUtils.mkdir_p(folder)
swift = %w[ConnectionActivityAttributes.swift ConnectionActivityWidget.swift]
swift.each { |file| FileUtils.cp(File.join(root, 'tool', file), folder) }

plist = {
  'CFBundleDevelopmentRegion' => '$(DEVELOPMENT_LANGUAGE)',
  'CFBundleDisplayName' => 'Stellune',
  'CFBundleExecutable' => '$(EXECUTABLE_NAME)',
  'CFBundleIdentifier' => '$(PRODUCT_BUNDLE_IDENTIFIER)',
  'CFBundleInfoDictionaryVersion' => '6.0',
  'CFBundleName' => '$(PRODUCT_NAME)',
  'CFBundlePackageType' => 'XPC!',
  'CFBundleShortVersionString' => '$(MARKETING_VERSION)',
  'CFBundleVersion' => '$(CURRENT_PROJECT_VERSION)',
  'NSExtension' => { 'NSExtensionPointIdentifier' => 'com.apple.widgetkit-extension' }
}
Xcodeproj::Plist.write_to_path(plist, File.join(folder, 'Info.plist'))

extension = project.targets.find { |target| target.name == name }
unless extension
  extension = project.new_target(:app_extension, name, :ios, '16.2')
  group = project.main_group.new_group(name, name)
  swift.each { |file| extension.add_file_references([group.new_file(file)]) }
  group.new_file('Info.plist')
  runner.add_dependency(extension)
  embed = runner.new_copy_files_build_phase('Embed Stellune Live Activity')
  embed.dst_subfolder_spec = '13'
  build_file = embed.add_file_reference(extension.product_reference)
  build_file.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy', 'CodeSignOnCopy'] }
  thin = runner.build_phases.find { |phase| phase.display_name == 'Thin Binary' }
  if thin
    runner.build_phases.delete(embed)
    runner.build_phases.insert(runner.build_phases.index(thin), embed)
  end
end

version = File.read(File.join(root, 'pubspec.yaml'))[/^version:\s*(\S+)/, 1]
marketing, build = version.split('+', 2)
extension.build_configurations.each do |config|
  app_config = runner.build_configurations.find { |item| item.name == config.name }
  bundle_id = app_config.build_settings.fetch('PRODUCT_BUNDLE_IDENTIFIER')
  config.build_settings.merge!(
    'APPLICATION_EXTENSION_API_ONLY' => 'YES',
    'CODE_SIGN_STYLE' => 'Automatic',
    'CURRENT_PROJECT_VERSION' => build || '1',
    'GENERATE_INFOPLIST_FILE' => 'NO',
    'INFOPLIST_FILE' => "#{name}/Info.plist",
    'IPHONEOS_DEPLOYMENT_TARGET' => '16.2',
    'MARKETING_VERSION' => marketing,
    'PRODUCT_BUNDLE_IDENTIFIER' => "#{bundle_id}.connection",
    'PRODUCT_NAME' => name,
    'SKIP_INSTALL' => 'YES',
    'SWIFT_VERSION' => '5.0',
    'TARGETED_DEVICE_FAMILY' => '1,2'
  )
end
project.save
