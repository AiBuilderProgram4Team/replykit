# ReplyKit for Android

The native Android checkpoint includes an offline QWERTY keyboard and a screenshot workspace. Share one image to ReplyKit or choose one in the app, review the preview, and run on-device Chinese and English OCR. Correct the excerpt and confirm it to see two local reply templates. Use Copy and paste in the original app. The keyboard types directly into the selected field and exposes no send action.

**Capture one frame** opens Android's own screen-sharing prompt. Choose a single app when Android offers the option, then return to ReplyKit to review the snapshot. Stopping the active capture discards the pending frame. Clear the workspace to remove the current preview and text immediately. The workspace also expires after two minutes.

## Build and test

Use JDK 21 and Android SDK Platform 36. The app supports Android 10 and newer, with verification recorded per environment. Point `JAVA_HOME` and `ANDROID_HOME` at your installations.

```sh
./dev verify android
./dev verify android-emulator
```

The second command requires a booted emulator. It changes the keyboard temporarily to test typing in a separate synthetic app. Start the emulator with an empty test profile and use `ANDROID_SERIAL` when needed to select it.

Install `apps/android/app/build/outputs/apk/debug/app-debug.apk` with `adb install -r`. Open ReplyKit and use **Enable the keyboard**, then **Switch keyboard**. Switch to the system IME for Chinese typing.

The Android build has no network permission. Model inference and shared runtime integration remain open. See the [U28 checkpoint](../../evidence/U28.md) for verification scope.
