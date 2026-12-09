#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministic, idempotent Xcode project wiring for rawtty iOS:
# - Configures Runner target (entitlements, Team 6V5RB8BBLZ, static librawtty_core.a + libghostty-vt-fat.a).
# - Adds pure-Swift NotificationServiceExtension target (io.nullhex.rawtty.nse) OUTSIDE Runner pods.
# - Links local SwiftPM package RawttyPushCrypto ONLY to NotificationServiceExtension.
# - Embeds NotificationServiceExtension.appex into Runner.

require 'xcodeproj'

IOS_DIR = File.expand_path('..', __dir__)
PROJ_PATH = File.join(IOS_DIR, 'Runner.xcodeproj')
TEAM_ID = ENV.fetch('APPLE_TEAM_ID', '6V5RB8BBLZ')
RUNNER_BUNDLE_ID = 'io.nullhex.rawtty'
NSE_TARGET_NAME = 'NotificationServiceExtension'
NSE_BUNDLE_ID = 'io.nullhex.rawtty.nse'
LA_TARGET_NAME = 'RawttyLiveActivityExtension'
LA_BUNDLE_ID = 'io.nullhex.rawtty.liveactivity'
DEPLOYMENT_TARGET = '15.0'
LA_DEPLOYMENT_TARGET = '16.2'

project = Xcodeproj::Project.open(PROJ_PATH)

runner_target = project.targets.find { |t| t.name == 'Runner' }
raise 'Runner target not found in Runner.xcodeproj' unless runner_target

# 1. Configure Runner target settings + static native libraries (Runner ONLY, never NSE).
# Force-undefined (-u) each flutter_rust_bridge C FFI entrypoint instead of -force_load so ld
# extracts only the referenced Rust/FRB + libghostty-vt objects (avoiding unused compiler_builtins
# colliding with Zig's compiler_rt.o) while -export_dynamic preserves and exports them for dlsym.
frb_ffi_symbols = %w[
  _frb_create_shutdown_callback
  _frb_dart_fn_deliver_output
  _frb_dart_opaque_dart2rust_encode
  _frb_dart_opaque_drop_thread_box_persistent_handle
  _frb_dart_opaque_rust2dart_decode
  _frb_free_wire_sync_rust2dart_dco
  _frb_free_wire_sync_rust2dart_sse
  _frb_get_rust_content_hash
  _frb_init_frb_dart_api_dl
  _frb_pde_ffi_dispatcher_primary
  _frb_pde_ffi_dispatcher_sync
  _frb_rust_vec_u8_free
  _frb_rust_vec_u8_new
  _frb_rust_vec_u8_resize
  _free_zero_copy_buffer_f32
  _free_zero_copy_buffer_f64
  _free_zero_copy_buffer_i8
  _free_zero_copy_buffer_i16
  _free_zero_copy_buffer_i32
  _free_zero_copy_buffer_i64
  _free_zero_copy_buffer_u8
  _free_zero_copy_buffer_u16
  _free_zero_copy_buffer_u32
  _free_zero_copy_buffer_u64
  _store_dart_post_cobject
].freeze

runner_ldflags = [
  '$(inherited)',
  '-Wl,-export_dynamic',
  *frb_ffi_symbols.map { |sym| "-Wl,-u,#{sym}" },
  '$(PROJECT_DIR)/../../rust/target/aarch64-apple-ios/release/librawtty_core.a',
  '$(PROJECT_DIR)/../../third_party/libghostty-vt/out/ios/ghostty-vt.xcframework/ios-arm64/libghostty-vt-fat.a',
  '-lc++',
  '-framework', 'AVFoundation',
  '-framework', 'Security',
  '-framework', 'UserNotifications',
  '-weak_framework', 'ActivityKit',
]

runner_target.build_configurations.each do |config|
  bs = config.build_settings
  bs['DEVELOPMENT_TEAM'] = TEAM_ID
  bs['PRODUCT_BUNDLE_IDENTIFIER'] = RUNNER_BUNDLE_ID
  bs['CODE_SIGN_ENTITLEMENTS'] = 'Runner/Runner.entitlements'
  bs['IPHONEOS_DEPLOYMENT_TARGET'] = DEPLOYMENT_TARGET
  bs['SWIFT_VERSION'] = '5.0'
  # Preserve global C/FRB symbols in Release/Archive builds for Dart DynamicLibrary.process().
  bs.delete('DEAD_CODE_STRIPPING')
  bs['STRIP_STYLE'] = 'non-global'
  # Only link device static libs for iphoneos builds; simulator uses separate slice if ever built.
  bs['OTHER_LDFLAGS[sdk=iphoneos*]'] = runner_ldflags
  if ENV['IOS_SIGNING_STYLE'] == 'Manual'
    bs['CODE_SIGN_STYLE'] = 'Manual'
    bs['CODE_SIGN_IDENTITY[sdk=iphoneos*]'] = 'Apple Distribution'
    bs['PROVISIONING_PROFILE_SPECIFIER'] = "match AppStore #{RUNNER_BUNDLE_ID}"
  end
end

# 1b. Ensure Shared group + RawttyActivityAttributes.swift exist and compile into Runner.
shared_group = project.main_group.children.find { |g| g.display_name == 'Shared' } ||
               project.main_group.new_group('Shared', 'Shared')
shared_attr_ref = shared_group.files.find { |f| f.path == 'RawttyActivityAttributes.swift' } ||
                  shared_group.new_file('RawttyActivityAttributes.swift')
unless runner_target.source_build_phase.files_references.include?(shared_attr_ref)
  runner_target.source_build_phase.add_file_reference(shared_attr_ref)
end

# 2. Ensure NotificationServiceExtension group + files exist.
nse_group = project.main_group.children.find { |g| g.display_name == NSE_TARGET_NAME } ||
            project.main_group.new_group(NSE_TARGET_NAME, NSE_TARGET_NAME)

swift_ref = nse_group.files.find { |f| f.path == 'NotificationService.swift' } ||
            nse_group.new_file('NotificationService.swift')
nse_group.files.find { |f| f.path == 'Info.plist' } || nse_group.new_file('Info.plist')
nse_group.files.find { |f| f.path == 'NotificationServiceExtension.entitlements' } ||
  nse_group.new_file('NotificationServiceExtension.entitlements')

# 3. Create or fetch NotificationServiceExtension target.
nse_target = project.targets.find { |t| t.name == NSE_TARGET_NAME }
unless nse_target
  nse_target = project.new_target(
    :app_extension,
    NSE_TARGET_NAME,
    :ios,
    DEPLOYMENT_TARGET
  )
end

unless nse_target.source_build_phase.files_references.include?(swift_ref)
  nse_target.source_build_phase.add_file_reference(swift_ref)
end
unless nse_target.source_build_phase.files_references.include?(shared_attr_ref)
  nse_target.source_build_phase.add_file_reference(shared_attr_ref)
end

generated_xcconfig = project.files.find { |f| f.path == 'Flutter/Generated.xcconfig' }
raise 'Flutter/Generated.xcconfig not found in Runner.xcodeproj' unless generated_xcconfig

nse_target.build_configurations.each do |config|
  # Inherit ONLY Flutter/Generated.xcconfig (FLUTTER_BUILD_NAME/NUMBER; zero Pods/Flutter linker flags).
  config.base_configuration_reference = generated_xcconfig
  bs = config.build_settings
  bs['DEVELOPMENT_TEAM'] = TEAM_ID
  bs['PRODUCT_NAME'] = '$(TARGET_NAME)'
  bs['PRODUCT_BUNDLE_IDENTIFIER'] = NSE_BUNDLE_ID
  bs['INFOPLIST_FILE'] = "#{NSE_TARGET_NAME}/Info.plist"
  bs['CODE_SIGN_ENTITLEMENTS'] = "#{NSE_TARGET_NAME}/#{NSE_TARGET_NAME}.entitlements"
  bs['IPHONEOS_DEPLOYMENT_TARGET'] = DEPLOYMENT_TARGET
  bs['SWIFT_VERSION'] = '5.0'
  bs['SKIP_INSTALL'] = 'YES'
  bs['TARGETED_DEVICE_FAMILY'] = '1,2'
  bs['MARKETING_VERSION'] = '$(FLUTTER_BUILD_NAME)'
  bs['CURRENT_PROJECT_VERSION'] = '$(FLUTTER_BUILD_NUMBER)'
  bs['GENERATE_INFOPLIST_FILE'] = 'NO'
  bs['LD_RUNPATH_SEARCH_PATHS'] = ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks']
  # Ensure pure-Swift NSE has zero inherited Flutter/Rust linker flags.
  bs['OTHER_LDFLAGS'] = [
    '$(inherited)',
    '-framework', 'UserNotifications',
    '-framework', 'Security',
    '-weak_framework', 'ActivityKit',
  ]
  if ENV['IOS_SIGNING_STYLE'] == 'Manual'
    bs['CODE_SIGN_STYLE'] = 'Manual'
    bs['CODE_SIGN_IDENTITY[sdk=iphoneos*]'] = 'Apple Distribution'
    bs['PROVISIONING_PROFILE_SPECIFIER'] = "match AppStore #{NSE_BUNDLE_ID}"
  end
end

# 4. Wire local SwiftPM package RawttyPushCrypto ONLY into NotificationServiceExtension.
pkg_ref = project.root_object.package_references.find do |ref|
  ref.isa == 'XCLocalSwiftPackageReference' && ref.relative_path == 'RawttyPushCrypto'
end
unless pkg_ref
  pkg_ref = project.new(Xcodeproj::Project::Object::XCLocalSwiftPackageReference)
  pkg_ref.relative_path = 'RawttyPushCrypto'
  project.root_object.package_references << pkg_ref
end

prod_dep = nse_target.package_product_dependencies.find { |d| d.product_name == 'RawttyPushCrypto' }
unless prod_dep
  prod_dep = project.new(Xcodeproj::Project::Object::XCSwiftPackageProductDependency)
  prod_dep.product_name = 'RawttyPushCrypto'
  prod_dep.package = pkg_ref
  nse_target.package_product_dependencies << prod_dep
end

# Add product dependency to NSE Frameworks build phase so Xcode links RawttyPushCrypto.
has_pkg_build_file = nse_target.frameworks_build_phase.files.any? do |bf|
  bf.product_ref == prod_dep
end
unless has_pkg_build_file
  bf = project.new(Xcodeproj::Project::Object::PBXBuildFile)
  bf.product_ref = prod_dep
  nse_target.frameworks_build_phase.files << bf
end

# 5. Ensure RawttyLiveActivityExtension (Dynamic Island & Lock Screen WidgetKit extension) exists.
la_group = project.main_group.children.find { |g| g.display_name == LA_TARGET_NAME } ||
           project.main_group.new_group(LA_TARGET_NAME, LA_TARGET_NAME)

la_swift_ref = la_group.files.find { |f| f.path == 'RawttyLiveActivityWidget.swift' } ||
               la_group.new_file('RawttyLiveActivityWidget.swift')
la_group.files.find { |f| f.path == 'Info.plist' } || la_group.new_file('Info.plist')
la_group.files.find { |f| f.path == "#{LA_TARGET_NAME}.entitlements" } ||
  la_group.new_file("#{LA_TARGET_NAME}.entitlements")

la_target = project.targets.find { |t| t.name == LA_TARGET_NAME }
unless la_target
  la_target = project.new_target(
    :app_extension,
    LA_TARGET_NAME,
    :ios,
    LA_DEPLOYMENT_TARGET
  )
end

unless la_target.source_build_phase.files_references.include?(la_swift_ref)
  la_target.source_build_phase.add_file_reference(la_swift_ref)
end
unless la_target.source_build_phase.files_references.include?(shared_attr_ref)
  la_target.source_build_phase.add_file_reference(shared_attr_ref)
end

la_target.build_configurations.each do |config|
  config.base_configuration_reference = generated_xcconfig
  bs = config.build_settings
  bs['DEVELOPMENT_TEAM'] = TEAM_ID
  bs['PRODUCT_NAME'] = '$(TARGET_NAME)'
  bs['PRODUCT_BUNDLE_IDENTIFIER'] = LA_BUNDLE_ID
  bs['INFOPLIST_FILE'] = "#{LA_TARGET_NAME}/Info.plist"
  bs['CODE_SIGN_ENTITLEMENTS'] = "#{LA_TARGET_NAME}/#{LA_TARGET_NAME}.entitlements"
  bs['IPHONEOS_DEPLOYMENT_TARGET'] = LA_DEPLOYMENT_TARGET
  bs['SWIFT_VERSION'] = '5.0'
  bs['SKIP_INSTALL'] = 'YES'
  bs['TARGETED_DEVICE_FAMILY'] = '1,2'
  bs['MARKETING_VERSION'] = '$(FLUTTER_BUILD_NAME)'
  bs['CURRENT_PROJECT_VERSION'] = '$(FLUTTER_BUILD_NUMBER)'
  bs['GENERATE_INFOPLIST_FILE'] = 'NO'
  bs['LD_RUNPATH_SEARCH_PATHS'] = ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks']
  bs['OTHER_LDFLAGS'] = [
    '$(inherited)',
    '-framework', 'WidgetKit',
    '-framework', 'SwiftUI',
    '-framework', 'ActivityKit',
  ]
  if ENV['IOS_SIGNING_STYLE'] == 'Manual'
    bs['CODE_SIGN_STYLE'] = 'Manual'
    bs['CODE_SIGN_IDENTITY[sdk=iphoneos*]'] = 'Apple Distribution'
    bs['PROVISIONING_PROFILE_SPECIFIER'] = "match AppStore #{LA_BUNDLE_ID}"
  end
end

# 6. Embed NotificationServiceExtension.appex and RawttyLiveActivityExtension.appex into Runner target.
unless runner_target.dependencies.any? { |d| d.target == nse_target }
  runner_target.add_dependency(nse_target)
end
unless runner_target.dependencies.any? { |d| d.target == la_target }
  runner_target.add_dependency(la_target)
end

embed_phase = runner_target.copy_files_build_phases.find { |p| p.name == 'Embed Foundation Extensions' }
unless embed_phase
  embed_phase = runner_target.new_copy_files_build_phase('Embed Foundation Extensions')
  embed_phase.dst_subfolder_spec = '13' # PlugIns
  embed_phase.dst_path = ''
end

[nse_target, la_target].each do |ext_target|
  unless embed_phase.files_references.include?(ext_target.product_reference)
    build_file = embed_phase.add_file_reference(ext_target.product_reference)
    build_file.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
  end
end

# Place Embed Foundation Extensions BEFORE Flutter's "Thin Binary" script phase
# to prevent Xcode 15+ "Cycle inside Runner" build errors.
thin_idx = runner_target.build_phases.index { |p| p.respond_to?(:name) && p.name == 'Thin Binary' }
embed_idx = runner_target.build_phases.index(embed_phase)
if thin_idx && embed_idx && embed_idx > thin_idx
  runner_target.build_phases.delete(embed_phase)
  runner_target.build_phases.insert(thin_idx, embed_phase)
end

project.save
puts "Wired Runner + #{NSE_TARGET_NAME} + #{LA_TARGET_NAME} in #{PROJ_PATH}"
