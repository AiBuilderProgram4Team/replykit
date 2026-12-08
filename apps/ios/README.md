# Native iOS spike

U02 includes a SwiftUI app, a UIKit keyboard extension, and a manual context store. It stages explicitly entered text for at most five minutes. The keyboard runs with Full Access off and does basic local input. If you need to transfer staged text, copy it from the app and confirm the destination yourself. [Manual import decision](../../docs/adr/ADR-002-manual-context-spike.md)

## Local verification

From this directory on macOS with Xcode:

```sh
swift test
xcodebuild -project CommunicationSpike.xcodeproj -scheme CommunicationSpike \
  -configuration Debug -destination 'generic/platform=iOS Simulator' build
```

In a test simulator, enable **Communication Spike** under **Settings → General → Keyboard → Keyboards**. Stage synthetic text, then open the app’s practice field and switch to the extension. Verify typing, space, delete and switching keyboards. Stage again, copy explicitly, and revoke. Confirm that the staged status disappears after revocation. Use only synthetic fixtures.

A physical test requires a signing team with provisioning for both bundle identifiers and their shared App Group. Use only authorized test hardware and a synthetic host conversation. The project targets iOS 17 at build time. The simulator verification targets iOS 26.5.
