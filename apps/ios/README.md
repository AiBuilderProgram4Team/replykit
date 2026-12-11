# ReplyKit for iOS

ReplyKit includes a SwiftUI reply workspace, a UIKit keyboard extension, and encrypted per-conversation memory. It stages explicitly entered text for up to five minutes. The keyboard supports basic local input with Full Access off. To transfer staged text, copy it from the app and confirm the destination before pasting. [Manual import decision](../../docs/adr/ADR-002-manual-context-spike.md)

For a screenshot in a chat app, choose **分享 → ReplyKit 截圖助理** (under **顯示更多** if needed). Crop in the iOS screenshot editor, edit the recognized text, then choose **使用這段對話**. **回覆** compares two local strategies, **理解** shows observations and uncertainty, and **草稿** checks wording and tone. **追問** uses the Apple model on eligible iPhones, with the confirmed excerpt and a short conversation kept in the panel. Enable **附上回覆草稿** before asking if you also want a copyable model draft. Choose a draft to copy, close the screenshot editor, then paste into the original chat with your usual keyboard. [Screenshot verification](../../evidence/U14.md)

To stay in a chat, copy the desired message, switch to the ReplyKit keyboard and tap **貼上聊天紀錄**. Review the excerpt, then tap **回覆** for local suggestions or **Agent** for a tone check. Select a suggestion, tap **複製回覆**, confirm the recipient and paste manually. The pasted excerpt stays in the current keyboard input session for at most five minutes. The Simulator replay used Full Access off.

In **助理**, paste text from the system clipboard or choose **匯入聊天截圖**. Review the excerpt and tap **確認這段對話**. The keyboard shows the chosen excerpt and its expiry. Select a reply and tap **複製回覆**. Confirm the recipient and paste in the same chat app. If the keyboard cannot confirm the pasteboard write, use **ReplyKit → 助理 → 選擇並複製回覆** and pick the same number. The keyboard supports this flow with Full Access off in the verified Simulator configuration.

The keyboard's **Agent** tab can check whether a confirmed sentence sounds too direct. Confirm just the sentence you want checked. The result includes advice, an observed reason, and a tradeoff. **設定 → 模型與連線** shows local, self-hosted and managed status. The Debug Simulator can explicitly check the local gateway at `127.0.0.1:8765` without running inference.

## AI 回覆

1. 到 **設定 → OpenRouter 自備金鑰** 儲存專用且已限額的金鑰。工作區要啟用 ZDR-only、關閉提示與回覆記錄及資料廣播，並使用 OpenRouter 提供的 Azure 路由。**檢查連線**只讀取金鑰與路由資料。
2. 到 **助理** 確認要使用的片段，開啟 **AI 回覆**，核對要送出的文字後同意生成一次。ReplyKit 固定使用 GPT-5.4 Mini 的 Azure 路由。
3. 在聊天 App 的 ReplyKit 鍵盤點 **回覆 → AI 回覆** 預覽。選好候選後，點 **複製回覆**，核對對象後手動貼上。若鍵盤無法確認寫入，在主 App 的 **AI 回覆** 選同一個編號複製。

實際推論使用你的 OpenRouter 額度。iOS 鍵盤維持 Full Access 關閉。已知實測範圍見 [I03 證據](../../evidence/I03.md)。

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

1. Type a synthetic phrase into **貼入對話**. Tap **確認這段對話**, then **複製已確認的原文**. Open the help button and paste into **在這裡練習輸入** to verify the explicit copy.
2. Enable **ReplyKit** under **Settings → General → Keyboard → Keyboards**. In the practice field in **使用指南**, use the globe to select the extension. If the software keyboard is hidden, use Simulator’s **I/O → Keyboard → Toggle Software Keyboard**.
3. Type a letter, add a space, delete it, then switch back using the globe. Return to the workspace, tap **撤銷暫存** and confirm further copy is disabled.

## Automated Simulator UI replay

Install the iOS 26.5 Simulator runtime in Xcode. Run the full verification from the repository root. The runner creates a fresh iPhone 17 simulator.

```sh
./dev verify ios-simulator
```

The command runs the Swift tests, Simulator UI tests, and unsigned Release bundle check. Run `apps/ios/Tests/SimulatorUITests/run.sh` for UI tests alone. The runner installs the Synthetic Chat fixture and removes its temporary simulator and build artifacts. On failure it prints the path to the saved `.xcresult` when Xcode produced one. The Debug **本機建議耗時** row shows local reply timing. Device performance requires physical measurement.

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

Terminate `local.communication.spike` with `xcrun simctl terminate` if it is running. Tap **Synthetic composer**, choose the ReplyKit keyboard with Full Access off, type a letter and space, delete the space, then switch back with the globe. The letter should remain in the separate host's draft.

A physical test requires a signing team with provisioning for both bundle identifiers and their shared App Group. Use only authorized test hardware and a synthetic host conversation. The project targets iOS 17 at build time. The simulator verification targets iOS 26.5.

## Local context parser

The U03 parser accepts an explicitly supplied upright image and a whole-pixel rectangle measured from its top-left corner. It crops before running Apple Vision locally. The parser returns editable, ordered line candidates. It assigns left and right speakers only after the caller identifies that layout and leaves uncertain candidates unknown. Repeated text stays in the draft. A caller presents the candidates for correction before confirming a context snapshot. Confirmation preserves candidate IDs and provenance, bounds the payload and leaves recipient identity unverified.

Run `./dev verify ios` from the repository root. The OCR tests render synthetic frames in memory and report aggregate character edits per reference character, speaker accuracy, and missing and extra lines. Geometry matches a recognized line to its expected row for speaker scoring. The fixtures cover selected English and Traditional Chinese text layouts.

## Offline actions and explicit copy

Stage a synthetic phrase with a question mark in ReplyKit, then open **Synthetic Chat** and select the ReplyKit keyboard. **回覆**, **解析**, and **評估** show deterministic previews from that staged revision. **Agent** can check the tone of a confirmed excerpt. Use **返回鍵盤** for ordinary typing. Select a reply and tap **複製回覆**. The pasteboard item is local and expires with the staged revision. Check the recipient before pasting.

**Cancel** or a change to the host draft or selection clears the keyboard preview. When the app revokes, replaces, or expires the staged snapshot, a pending suggestion cannot be copied, even if the text of the replacement matches. Close and reopen the keyboard to test the host lifecycle. The ordinary keys remain available without context or Full Access. The mock reads only explicitly staged input.

The app's **擬回覆** action shows two strategies with their tradeoffs. Select a card, then tap **複製選中的回覆**. The local request uses the staged text as one message with an unknown speaker and recipient. Typing a different fragment disables suggestions and copying until you confirm it or clear the draft.

On a Debug iPhone build, stage a synthetic question and tap **擬回覆** in **回覆工作台**. Record the **本機建議耗時** duration for each successful replay. The sample measures the App Group read, context validation and local result preparation. It excludes switching apps, drawing the result and using the clipboard.

## Local memory and Session

**本機記憶** lets you create or open a local conversation by its ID. Explicitly enable memory for that conversation before entering a preference and its evidence. You can edit a preference, delete its evidence and dependent preference, or turn memory off and delete it for the active conversation. Memory expires after seven days and is stored only in the app's private encrypted database. The keyboard continues to use the separate transient staging area.

**刪除所有本機記憶** asks for confirmation, then removes the private store and its Keychain item. Use it if the encrypted store cannot be opened or to clear memory for every conversation. Enabling memory again requires new consent.

**對話整理** keeps manually selected lines in memory for up to five minutes. New segments stay separate until you confirm and match an older or newer overlap. Tap a line to correct its text or speaker. Stopping the session discards it.

In a Session, choose **截圖辨識範圍**, then open the system Files picker for a PNG, JPEG or HEIC file. ReplyKit runs OCR locally on the whole image, a half, or a custom rectangle. Review the uncertainty labels and confirm the room before selecting **另存一段**. To join the last segment, choose a direction and overlap count, compare the two sets of boundary lines, then select **確認重疊並加入**. Adjust the selection or save a separate segment if the boundaries differ. Choose **取消** when the room is uncertain. To use one saved segment for a reply, tap **用這段對話回覆**. Check the text in **助理** and confirm it before using the keyboard.

In **本機記憶**, search the selected conversation's preferences and their evidence. **更正這項偏好的依據** previews an edit. Confirming retires the former evidence and preferences derived from it, then saves the one preference confirmed in the dialog with its original expiry.

**匯出這段對話的偏好** asks for confirmation and a Files destination. The JSON contains current preferences and evidence for that conversation. Choose **On My iPhone** to keep the copy local. Exported copies have their own lifecycle outside ReplyKit.

**移除這項記憶…** lets you remove one preference or its evidence and all dependent preferences. The same evidence remains available to other preferences after a single preference is removed.

Expand **溝通目標** to search, add, edit or remove goals in the current conversation's encrypted memory. Search matches goal text and its reason, showing which field matched. **匯出這段對話的溝通目標** uses the same confirmation and Files destination flow to save a separate goals JSON.

When a Session is linked to a local conversation, open **回顧溝通結果** and tap **選用已儲存的溝通目標** to choose a goal from that conversation. The app checks the goal again before it evaluates or confirms an outcome. The review still requires your confirmation of the sent message and its linked reply.

## Release bundle verification

Run `apps/ios/Tests/check-release-bundle.sh` from the repository root for the unsigned Simulator package. To check the unsigned iPhoneOS package, export the approved public HTTPS address as `COMMUNICATION_PRIVACY_POLICY_URL` and run `apps/ios/Tests/check-release-bundle.sh --app-store`. The app shows **隱私權政策** when built with a valid address. Use the same approved URL in App Store Connect and the signed candidate.
