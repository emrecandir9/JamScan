# JamSCAN on Meta Quest 3 (2D panel, headset camera)

JamSCAN runs on Meta Quest 3 and 3S as a normal 2D Android window. On a
headset, the live scanner uses the headset's front passthrough camera in place
of a phone camera.

Story: S3-12. Status: tested on a Meta Quest 3 by Emre; the app works there as
on Android and iOS.

## How it works

Horizon OS gives apps the passthrough cameras only through Android Camera2.
The `camera` plugin uses CameraX, so it cannot open them. JamSCAN therefore
has a small native bridge:

| Part | File |
| --- | --- |
| Opens the camera, streams YUV frames, saves JPEG captures | `mobile/android/app/src/main/kotlin/com/jamscan/jamscan/QuestCamera.kt` |
| Connects the bridge and forwards permission results | `mobile/android/app/src/main/kotlin/com/jamscan/jamscan/MainActivity.kt` |
| `QuestLiveScanner`, the Dart side of the bridge | `mobile/lib/services/quest_live_scanner.dart` |
| Uses `QuestLiveScanner` when the device reports itself as a Quest | `mobile/lib/main.dart` |
| Shows the native preview texture | `mobile/lib/widgets/live_camera_view.dart` |
| Declares `horizonos.permission.HEADSET_CAMERA` and sets the panel size (640 × 960 dp) | `mobile/android/app/src/main/AndroidManifest.xml` |

The bridge picks the left passthrough camera, using Meta's
`com.meta.extra_metadata.camera_source` and `com.meta.extra_metadata.position`
tags. It prefers 1280 × 960 and passes on a frame about every 200 ms. From
there the code is the same as on phones: whole frames go to `POST /scans`, and
outlines are tracked between answers (see [RECOGNITION.md](RECOGNITION.md)).
Recognition errors are also handled as on phones (S3-08). On a phone nothing
changes: the app still uses the `camera` plugin.

## Requirements

- Meta Quest 3 or 3S on Horizon OS v74 or newer. Meta's documentation also
  mentions v76, so update the headset first.
- Developer mode turned on (a Meta developer account plus the Meta Horizon
  phone app: *Devices → Headset settings → Developer mode*).
- A USB-C data cable. Accept the "Allow USB debugging" prompt inside the
  headset.
- Passthrough turned on in the headset.

## Run it

1. Plug in the headset and check that it is listed:

   ```bash
   adb devices
   ```

2. Start the backend on the Mac, with the recognition index in place (see
   [RECOGNITION.md](RECOGNITION.md)):

   ```bash
   cd backend && python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
   ```

3. Let the headset reach the Mac's port 8000 over the USB cable:

   ```bash
   adb reverse tcp:8000 tcp:8000
   ```

4. Run the app on the headset. Without `--dart-define`, it uses the offline
   mock recognition, which is enough to test the camera:

   ```bash
   cd mobile && flutter run -d <quest device id> --dart-define=JAMSCAN_API_URL=http://localhost:8000
   ```

JamSCAN appears in the headset's app library under *Unknown sources*.

## What to check

1. **Permission**: opening the Scan tab asks for camera access. Allow it.
2. **Preview**: the panel shows the passthrough camera image, the right way up
   and with natural colours.
3. **Recognition**: hold an album cover about 40–60 cm in front of the
   headset. Once the server names the album, an outline follows the cover and
   the album appears in the results. Nothing is outlined before that.
4. **Errors**: stop the backend. The scan page should report the problem, and
   recover when the backend is back.
5. **Capture button**: the photo is taken from the headset camera.
6. **Leaving and returning**: switch tabs, take the headset off and on, and
   come back. The preview should restart.
7. **Phone**: the same build on an Android phone still uses the phone camera.

Collect the logs while testing:

```bash
adb logcat -s QuestCamera flutter
```

`QuestCamera` lists every camera with its Meta tags, the YUV sizes it offers,
and the camera and size it opened. `flutter` shows lines such as
`Quest analysis: frame 26, 1280x960, 35 ms, 1 covers`.

## Troubleshooting

- **Rotated preview or outlines**: the bridge treats the passthrough image as
  upright (`sensorDegrees` is 0). Change the rotation in
  `QuestLiveScanner.sensorDegrees` and in `questFrame`.
- **Red and blue swapped**: Meta notes this can happen after the first install
  on a freshly updated headset. Reboot the headset.
- **Permission**: Meta's pages disagree on whether `CAMERA`, `HEADSET_CAMERA`
  or both are needed. The app asks for whichever is missing and continues if
  either is granted. If opening then fails with `accessDenied`, tap "Allow
  camera access" to be asked for the missing one.
- **Camera unavailable**: Horizon OS can take the camera away, for example
  while the system menu is open. The app reopens it when it resumes or when the
  Scan tab is opened again.
- **"No passthrough camera found"**: the log lists every camera with its tags.
  Check which ID has `source=0`.
- **Panel size**: set by `<layout>` in `AndroidManifest.xml`.
