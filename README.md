# Sound Mixer

A per-app volume mixer for macOS 26/27, like the Windows Volume Mixer. It lives in the menu bar and can also be added to Control Center as a tile.

## Build and install

You need Xcode 26 or newer (full Xcode, not just the Command Line Tools). The Xcode project is checked in; `tools/genproj.py` regenerates it if you add or remove source files.

```sh
cd ~/Developer/SoundMixer
./build.sh
```

The script:

1. Regenerates `SoundMixer.xcodeproj` with `tools/genproj.py` if it's missing.
2. Builds the app and its Control Center extension with `xcodebuild`.
3. Installs the result to `~/Applications/SoundMixer.app` and launches it.

**Signing.** The script signs with the team of the first "Apple Development" certificate in your keychain. To pick a team yourself, run `DEVELOPMENT_TEAM=ABCDE12345 ./build.sh`. A free Apple ID added in Xcode › Settings › Accounts is enough. Without a certificate the build falls back to ad hoc signing, which has two drawbacks:

- macOS forgets the audio permission after every rebuild.
- The Control Center tile may not load.

## Permission

The first time you set an app below 100%, macOS asks for **System Audio Recording** permission. Allow it, then quit and reopen Sound Mixer.

If the permission is missing, nothing errors. Apps simply go silent, and the panel shows a link to System Settings › Privacy & Security › Screen & System Audio Recording.

## Control Center tile

1. Open Control Center and click **Edit Controls** at the bottom.
2. Search for **Sound Mixer** and drag the tile in.

Clicking the tile opens the mixer panel at the top right of the screen. To replace Apple's own item with this one:

- Remove Apple's Sound module in Edit Controls.
- Turn off System Settings › Menu Bar › Sound (or Control Center › Sound › "Don't show in menu bar").

Sound Mixer's own menu bar icon can be hidden with the "Show in Menu Bar" switch. You can still open the panel from the tile, or by opening the app again from ~/Applications.

## How it works

- Apps at 100% are left alone. Their audio takes the normal path with no added latency.
- When you lower or mute an app, Sound Mixer:
  1. Creates a Core Audio **process tap** for that app's processes (macOS 14.2+ API), set to *muted when tapped*.
  2. Creates a private **aggregate device**: your current output device plus the tap.
  3. Plays the tapped audio on that device at your volume, with about 30 ms of smoothing.
- Helper processes are grouped under the app you see, so browser tabs count as Safari or Chrome. The grouping uses the system's "responsible process" lookup.
- Levels are saved per app (by bundle ID) and restored when the app runs again.
- When the output device changes, disconnects, or changes sample rate, every tap is rebuilt on the new device.
- If Sound Mixer quits or crashes, the system removes its taps and apps play at full volume again.

## Known limits

- A lowered app gets roughly 10–20 ms of extra latency, more on Bluetooth.
- FaceTime is never tapped, because tapping calling apps breaks their echo cancellation. Its slider is greyed out.
- Volume tops out at 100%. There is no boost.
- Some outputs have no software volume control (many HDMI and DisplayPort displays). The master slider is disabled for them, but per-app sliders still work.
- On outputs with many channels, macOS's stereo mixdown can come out quieter. This is a known Core Audio tap issue.
- The Control Center tile opens the app through an App Intent (`openAppWhenRun`) with a `soundmixer://show` link as a fallback. If the tile ever does nothing, run `open soundmixer://show` in Terminal to check that the link side works.
