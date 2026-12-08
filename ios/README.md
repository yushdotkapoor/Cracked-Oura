# ios/

Swift code for the ring bridge lives here and nowhere else in the repo.

- `ios/RingCore/` - SwiftPM package with all pure logic (codec, drain, outbox,
  pairing). It must build and pass its tests on Linux as well as on the Mac,
  so Apple-only imports (CoreBluetooth, UIKit, SwiftUI, BackgroundTasks,
  Security, CryptoKit) are guarded with `#if canImport(...)`.
- `ios/App/` - the iPhone app target (XcodeGen `ios/project.yml`). It only
  compiles with Xcode on a Mac and is kept thin over RingCore.

## Swift toolchain on the Linux server

A user-level toolchain is installed with swiftly (the official swift.org
installer); no sudo was used and no shell profile was modified, so it must be
loaded explicitly in each shell:

    source ~/.local/share/swiftly/env.sh
    swift --version      # Swift 6.4.3, x86_64-unknown-linux-gnu

Everything lives under `~/.local/share/swiftly` (swiftly itself in `bin/`,
toolchains in `toolchains/`). `swiftly list` shows what is installed,
`swiftly update` moves to a newer release, and deleting that directory removes
it all.

swiftly reported that `libcurl4-openssl-dev` is not installed on this server
(it also names `gnupg2` and `pkg-config`, which Ubuntu 24.04 already provides
as `gnupg` and `pkgconf`). Building and testing a package that uses
Foundation and FoundationNetworking works without it. If a later build fails
looking for curl headers, the fix is:

    sudo apt-get install libcurl4-openssl-dev

## Running the package tests

    source ~/.local/share/swiftly/env.sh
    cd ios/RingCore
    swift build
    swift test                          # all tests
    swift test --filter RingCoreTests.SomeTestClass

Build products go to `ios/RingCore/.build/`, which must stay untracked.

On the Mac the same `swift test` works with the Xcode toolchain. The app
target is built there only:

    cd ios && xcodegen generate
    xcodebuild -scheme OuraRing ...

## Reinstalling the toolchain

Follow https://www.swift.org/install/linux/ : download
`swiftly-x86_64.tar.gz` and its `.sig` from download.swift.org, import the
swift.org keys (`https://www.swift.org/keys/all-keys.asc`), check
`gpg --verify swiftly-x86_64.tar.gz.sig swiftly-x86_64.tar.gz` reports a good
signature, then:

    ./swiftly init --no-modify-profile --assume-yes --quiet-shell-followup

swiftly verifies the toolchain's own signature before extracting it.
