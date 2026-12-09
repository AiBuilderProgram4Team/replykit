# Native iOS spike

U02 includes a SwiftUI app, a UIKit keyboard extension, and a manual context store. It stages explicitly entered text for at most five minutes. The keyboard runs with Full Access off and does basic local input. If you need to transfer staged text, copy it from the app and confirm the destination yourself. [Manual import decision](../../docs/adr/ADR-002-manual-context-spike.md)

## Local verification

From this directory on macOS with Xcode:

```sh
swift test
xcodebuild -project CommunicationSpike.xcodeproj -scheme CommunicationSpike \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData build
simulator=$(xcrun simctl create 'Communication Spike U02' \
  com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-26-5)
xcrun simctl boot "$simulator"
xcrun simctl bootstatus "$simulator" -b
xcrun simctl install "$simulator" DerivedData/Build/Products/Debug-iphonesimulator/CommunicationSpike.app
xcrun simctl launch "$simulator" local.communication.spike
```

1. Type a synthetic phrase into **Context to stage**. Tap **Stage context**, then **Copy staged text**. Paste into **Practice message** to verify the explicit copy.
2. Enable **Communication Spike** under **Settings → General → Keyboard → Keyboards**. In the practice field, use the globe to select the extension. If the software keyboard is hidden, use Simulator’s **I/O → Keyboard → Toggle Software Keyboard**.
3. Type a letter, add a space, delete it, then switch back using the globe. Tap **Revoke staged context** and confirm further copy is disabled.

## Automated Simulator UI replay

From the repository root, run the XCUITests on a fresh iPhone 17 simulator with iOS 26.5 installed:

```sh
apps/ios/Tests/SimulatorUITests/run.sh
```

The runner builds the app and its actual keyboard extension, installs the separate Synthetic Chat fixture, and exercises the copy-only flow and third-party keyboard. It prints test counts and removes its temporary simulator and result bundle. Use the Xcode Simulator tests for UI regressions and the Debug **Local reply** row to check that timing is displayed. Device performance requires physical measurement.

## Cross-app simulator verification

With the same simulator booted, build and launch the separate offline chat fixture from this directory on Apple silicon:

```sh
fixture="$PWD/Tests/Fixtures/SyntheticHost"
host_app="$(mktemp -d)/SyntheticHost.app"
mkdir -p "$host_app"
cp "$fixture/Info.plist" "$host_app/Info.plist"
xcrun --sdk iphonesimulator swiftc -parse-as-library -target arm64-apple-ios17.0-simulator \
  "$fixture/SyntheticHost.swift" -o "$host_app/SyntheticHost"
codesign --force --sign - "$host_app"
xcrun simctl install "$simulator" "$host_app"
xcrun simctl launch "$simulator" local.communication.synthetic-host
```

Terminate `local.communication.spike` with `xcrun simctl terminate` if it is running. Tap **Synthetic composer**, choose the Communication Spike keyboard with Full Access off, type a letter and space, delete the space, then switch back with the globe. The letter should remain in the separate host's draft.

A physical test requires a signing team with provisioning for both bundle identifiers and their shared App Group. Use only authorized test hardware and a synthetic host conversation. The project targets iOS 17 at build time. The simulator verification targets iOS 26.5.

## Local context parser

The U03 parser accepts an explicitly supplied upright image and a whole-pixel rectangle measured from its top-left corner. It crops before running Apple Vision locally. The parser returns editable, ordered line candidates. It assigns left and right speakers only after the caller identifies that layout and leaves uncertain candidates unknown. Repeated text stays in the draft. A caller presents the candidates for correction before confirming a context snapshot. Confirmation preserves candidate IDs and provenance, bounds the payload and leaves recipient identity unverified.

Run `swift test --package-path apps/ios` from the repository root. The held-out test renders its synthetic frames in memory and reports aggregate character edits per reference character, speaker accuracy, and missing and extra lines. Geometry matches a recognized line to its expected row for speaker scoring, independently of transcription. The fixtures cover selected English and Traditional Chinese text layouts. This unit does not add a capture source or a photo import screen.

## Offline actions and explicit copy

Stage a synthetic phrase with a question mark in the app, then open **Synthetic Chat** and select the Communication Spike keyboard. **Reply**, **Understand**, and **Review** show deterministic mock previews from that staged revision. Each preview identifies the action to choose in **Offline suggestions** in the containing app. There, choose the same action and tap **Copy suggestion**. The pasteboard item is local and expires with the staged revision. Check the unverified destination before pasting.

**Cancel** or a change to the host draft or selection clears the keyboard preview. When the app revokes, replaces, or expires the staged snapshot, a pending suggestion cannot be copied, even if the text of the replacement matches. Close and reopen the keyboard to test the host lifecycle. The ordinary keys remain available without context or Full Access. The mock reads only explicitly staged input.

The app's **Reply** result shows two strategies with their tradeoffs. **Copy suggestion** copies the first reply, and **Copy alternative** copies the second. The local request uses the staged text as one message with an unknown speaker and recipient.

On a Debug iPhone build, stage a synthetic question and tap **Reply** in **Offline suggestions**. Record the **Local reply** duration shown below the result for each successful replay. The sample measures the App Group read, context validation and mock result preparation. It excludes switching apps, drawing the result and using the clipboard.

## Local memory and Session

**Local memory** lets you create or open a local conversation by its ID. Explicitly enable memory for that conversation before entering a preference and its evidence. You can edit a preference, delete its evidence and dependent preference, or turn memory off and delete it for the active conversation. Memory expires after seven days and is stored only in the app's private encrypted database. The keyboard continues to use the separate transient staging area.

**Delete all local memory** asks for confirmation, then removes the private store and its Keychain item. Use it if the encrypted store cannot be opened or to clear memory for every conversation. Enabling memory again requires new consent.

**Local session** keeps manually selected lines in memory for up to five minutes. New segments stay separate until you confirm and match an older or newer overlap. Tap a line to correct its text or speaker. Stopping the session discards it.

## Release bundle verification

Run `apps/ios/Tests/check-release-bundle.sh` from the repository root for the unsigned Simulator package. To check the unsigned iPhoneOS package, export the approved public HTTPS address as `COMMUNICATION_PRIVACY_POLICY_URL` and run `apps/ios/Tests/check-release-bundle.sh --app-store`. The app shows **Privacy policy** when built with a valid address. Use the same approved URL in App Store Connect and the signed candidate.
