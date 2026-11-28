# Isolated HD signing regression tests

This fixture runs ten XCTest cases against the real `HDAccountMonitoredSendViewController` entrypoints in an isolated, generated project. It uses deterministic public test seed material and synthetic transactions; it does not start the wallet, instantiate the production app delegate, use the camera, contact peers, or publish transactions. Signature bytes in assembly tests are placeholders with the real derived public key, so these checks cover assembly and script consistency, not ECDSA signature validity.

## Generate

Requires Xcode, Ruby with the `xcodeproj` gem (the example uses Homebrew CocoaPods), generated CocoaPods support files, and the Pods project. This harness currently targets arm64 iOS Simulator only. Install the checked-in dependencies with `pod install --deployment`, not `pod update`. From the repository root run:

```sh
GEM_HOME="$(brew --prefix cocoapods)/libexec" "$(brew --prefix ruby)/bin/ruby" \
  Tests/HDRegression/generate_project.rb \
  --openssl-lib-dir /path/to/openssl-simulator-libraries
```

The default generated destination is `../verification/HDRegression`, outside the checkout. The generator reads the app target's source file references and build settings; it does not edit the app project, Podfile, or lockfile. It builds only a separate inert UIKit host and this test file, with a standalone shared `HDRegression` scheme.

The locked OpenSSL CocoaPod archives target device platforms and cannot be linked into an arm64 simulator binary. To run on an arm64 simulator, build same-release OpenSSL 1.0.1j simulator archives in a sibling verification directory and pass their directory with `--openssl-lib-dir`. This override is applied only to the generated harness and puts the provided directory before the Pods search paths; it does not modify Pod files or replace the locked dependency. Use `Tests/HDRegression/build_simulator_openssl.sh [OUTPUT_DIR]` to rebuild the simulator-only archives. It downloads the 1.0.1j source tarball, verifies SHA-256 `1b60ca8789ba6f03e8ef20da2293b8dc131c39d83814e775069f02d26354edf3`, configures `BSD-generic64 no-asm no-shared no-dso`, and builds with the iPhoneSimulator SDK clang for arm64. Its default output is the sibling `verification/openssl-1.0.1j` directory. These archives are a harness-only rebuild of the locked dependency release, not the locked production archives.

## Run

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild test -project ../verification/HDRegression/HDRegression.xcodeproj \
  -scheme HDRegression -destination 'platform=iOS Simulator,id=SIMULATOR-UUID' \
  -parallel-testing-enabled NO \
  -derivedDataPath ../verification/HDRegression/DerivedData \
  -resultBundlePath ../verification/HDRegression/HDRegression.xcresult
```

Choose an available iOS Simulator UUID with `xcrun simctl list devices available` (a new disposable simulator is recommended). No physical device installation is involved.
