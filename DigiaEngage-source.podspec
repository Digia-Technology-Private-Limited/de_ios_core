# Local DEVELOPMENT podspec — compiles DigiaEngage from SOURCE.
#
# Purpose: fast iteration on the SDK's Swift sources WITHOUT rebuilding the fat
# xcframework (Scripts/build-fat-xcframework.sh). It lists `source_files` + the SPM
# dependencies as real pods (Lottie, SDWebImage*) instead of vendoring a prebuilt
# binary — so a consuming app compiles Sources/DigiaEngage directly and picks up
# edits on the next build.
#
# Same pod NAME ('DigiaEngage') and version as the production DigiaEngage.podspec (the
# FAT binary), so a consumer's `s.dependency 'DigiaEngage'` is satisfied by either spec.
# The local harness selects this file explicitly with CocoaPods `:path =>` — CocoaPods accepts a
# podspec file as a path source and uses this directory as the development-pod root. This keeps
# uncommitted working-tree edits visible and never shadows the trunk/fat spec for other consumers.
#
# Consumed by medihub-rn: link ios/core in local-packages.json and set
# DIGIA_IOS_SDK_MODE=source (the default). scripts/localIosPods.js then points the
# Podfile at THIS spec via `:path =>`. Switch DIGIA_IOS_SDK_MODE=fat to use the
# locally-built DigiaEngage.xcframework (DigiaEngage.podspec) for final testing.
#
# NOT published to trunk — that is DigiaEngage.podspec (the fat binary). Because the
# deps are NOT baked in here, a consumer must let Lottie/SDWebImage* resolve as pods.

Pod::Spec.new do |s|
  s.name             = 'DigiaEngage'
  s.version          = '4.8.0'
  s.summary          = 'Digia Engage iOS SDK — SDUI native rendering layer (local source build).'
  s.homepage         = 'https://github.com/Digia-Technology-Private-Limited/digia_engage_iOS'
  s.license          = { :type => 'BUSL-1.1', :file => 'LICENSE' }
  s.authors          = { 'Digia Engineering' => 'engg@digia.tech' }

  # CocoaPods requires source metadata for linting and for direct `:podspec =>` consumers. The
  # Medihub development path uses `:path => DigiaEngage-source.podspec`, so CocoaPods ignores this
  # checkout source and compiles this directory directly. Keep the fallback local and deterministic
  # for any tooling that evaluates the podspec outside that path-source workflow.
  s.source           = {
    :git => "file://#{__dir__}",
    :commit => `git -C #{__dir__} rev-parse HEAD`.strip,
  }

  s.ios.deployment_target = '15.0'
  # MUST be 6.0 to match the SDK's own builds (FatBuild/SharedBuild project.yml SWIFT_VERSION,
  # Package.swift swift-tools 6.0) — the sources are written for Swift 6 LANGUAGE MODE. With this,
  # the source build has the SAME effective Swift settings as the FatBuild (verified via
  # `xcodebuild -showBuildSettings`: SWIFT_VERSION 6.0, no default-actor-isolation override).
  s.swift_version    = '6.0'

  # Compile from source (no vendored_frameworks). Sources/DigiaEngage is pure Swift — resource
  # bundles keep SDK-owned assets available to local source consumers. Two Objective-C sources:
  # the `+load` that starts the launch splash hook (Swift cannot define `+load`; its header stays
  # private, so the pod's module is unchanged for hosts; CocoaPods links static pods with -ObjC),
  # and the shield trampoline (the leaf-ObjC `@try/@catch` shim in Sources/DigiaEngageObjC), which
  # compiles into the same target so Swift sees `DigiaTry` through the umbrella header with no
  # import. That header is unavoidably public in this single-target dev-source build (a private
  # header would be invisible to Swift); the published fat binary is built via
  # FatBuild/project.yml, where the shim is a separate static library whose headers never ship.
  s.source_files     = ['Sources/DigiaEngage/**/*.swift', 'Sources/DigiaEngageSplashLoader/**/*.{h,m}', 'Sources/DigiaEngageObjC/**/*.{h,m}']
  s.private_header_files = 'Sources/DigiaEngageSplashLoader/include/*.h'
  s.resource_bundles = {
    'DigiaEngage' => ['Sources/DigiaEngage/Resources/**/*']
  }

  # Deps as real pods (NOT baked in, unlike the fat binary). These MUST match SharedBuild/Podfile
  # (the SDK's own known-good pod set) so the source build co-exists with a host app that already
  # pulls SDWebImage* — e.g. expo-image pins SDWebImageSVGCoder '~> 1.7.0', which the open '>= 1.7.0'
  # here satisfies. NB the CocoaPods pod for Lottie is `lottie-ios` (module `Lottie`); the SPM
  # product name `Lottie` is not a trunk pod.
  s.dependency 'lottie-ios', '~> 4.5'
  s.dependency 'SDWebImageSwiftUI', '~> 3.1'
  s.dependency 'SDWebImageSVGCoder', '>= 1.7.0'
  s.dependency 'DigiaVideoEngine', '1.1.0'
end
