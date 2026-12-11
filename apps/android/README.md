# ReplyKit for Android

The native Android checkpoint includes an offline QWERTY keyboard and a screenshot workspace. Share one image to ReplyKit or choose one in the app, review the preview, and run on-device Chinese and English OCR. Correct the excerpt and confirm it to see two local reply templates. Use Copy and paste in the original app. The keyboard types directly into the selected field and exposes no send action.

Choose **Type or paste conversation** to enter text or use the system Paste command. Confirm the excerpt to see the same offline reply choices. Editing requires a new confirmation. Clear the workspace when done.

From an app that offers sharing, choose **Share → ReplyKit** for selected text or a single screenshot. If a conversation is already open, **Cancel** keeps your current draft and **Replace** opens the new text or image for review.

**Capture one frame** opens Android's own screen-sharing prompt. Choose a single app when Android offers the option, then return to ReplyKit to review the snapshot. Cancelling the prompt keeps the current conversation. Stopping the active capture discards the pending frame. Clear the workspace to remove the current preview and text immediately. The workspace also expires after two minutes.

## Build and test

Use JDK 21 and Android SDK Platform 36. The app supports Android 10 and newer, with verification recorded per environment. Point `JAVA_HOME` and `ANDROID_HOME` at your installations.

```sh
./dev verify android
./dev verify android-emulator
```

The second command requires a booted emulator. It changes the keyboard temporarily to test typing in a separate synthetic app. Start the emulator with an empty test profile and use `ANDROID_SERIAL` when needed to select it.

Install `apps/android/app/build/outputs/apk/debug/app-debug.apk` with `adb install -r`. Open ReplyKit and use **Enable the keyboard**, then **Switch keyboard**. Switch to the system IME for Chinese typing.

The Release APK has no Internet permission. Model inference and shared runtime integration for user conversations remain open. See the [U28 checkpoint](../../evidence/U28.md) for verification scope.

## Debug runtime fixture

The Debug-only fixture screen sends the repository’s fixed synthetic request to the local shared runtime. It uses the gateway’s fixture clock and displays a preview only. Screenshot OCR and chat text stay in the main workspace. Release omits the fixture screen, asset and Internet permission.

With the Debug APK installed on a test emulator, use a fresh loopback bearer in a shell at the repository root.

```sh
runtime_token="$(.venv/bin/python -c 'import secrets; print(secrets.token_urlsafe())')"
runtime_port=8765
COMM_GATEWAY_TOKEN="$runtime_token" COMM_GATEWAY_PORT="$runtime_port" \
  .venv/bin/python -m services.runtime.dev_gateway &
runtime_pid=$!
adb reverse "tcp:$runtime_port" "tcp:$runtime_port"
adb shell am start -n app.replykit.android/.RuntimeFixtureActivity \
  --ei runtime_port "$runtime_port" --es runtime_token "$runtime_token"
```

Tap **Run synthetic runtime reply**. The local gateway should return two suggestions. When finished, stop the gateway with `kill "$runtime_pid"`, run `adb reverse --remove "tcp:$runtime_port"`, and unset `runtime_token`.

To verify the four sections used by the private iOS Demo, use the same steps with `services.runtime.managed_screenshot` and its `COMM_MANAGED_SCREENSHOT_TOKEN` and `COMM_MANAGED_SCREENSHOT_PORT` environment variables. Add `--ez managed_workspace_fixture true` to the Android launch command. Tap **Run synthetic managed workspace**. It sends only the built-in practice example and requires a fixture-mode server. Confirmed chat content, live providers and release builds are outside this check.

## Private HTTPS preview

An operator can provision the Debug app with an unexpired `live` / `confirmedExcerpt` session issued by the authorized private HTTPS Gateway. The device receives the Gateway credential. The backend handles the provider API key.

```sh
adb shell -T 'run-as app.replykit.android sh -c "set -C; umask 077; cat > cache/replykit-managed-test.json"' < "$managed_session_file"
```

Confirm the current excerpt, then use **Analyze confirmed text with managed AI** after reviewing the disclosure. **Discuss with managed AI** accepts explicitly sent questions in the same workspace. A question can include up to one previous exchange. The app consumes the enrollment file and holds it in memory for that short session. Editing or leaving the workspace discards the result. The Release APK omits the private preview.
