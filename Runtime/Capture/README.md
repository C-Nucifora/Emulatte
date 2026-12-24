# Window capture

`WindowCapture` saves screenshots of a window and records it to an `.mp4` file. Nothing in the player calls it yet.

## Frames

A `CaptureFrame` is one BGRA8 picture. The fourth byte is ignored, so captures are opaque.

| Initializer | Ownership | Cost when recording |
| --- | --- | --- |
| `init(pixels:width:height:bytesPerRow:)` | Borrowed until the call returns | One copy |
| `init(surface:)` | Borrowed until the call returns | One copy |
| `init(pixelBuffer:)` | Handed over, never written again | No copy at the movie's size |

Screenshots read all three in place.

Borrowed memory is copied because both frame paths reuse it. A surface pool has three slots, and a recorder that held one would stall the guest. To record without a CPU copy, the window code can blit each frame into its own IOSurface-backed `CVPixelBuffer` on the GPU and hand that over once the command buffer completes.

A ring with RGBA pixels must be converted to BGRA first. The presenter already does this.

## Screenshots

```swift
let png = try Screenshot.pngData(frame)
try Screenshot.copy(frame)  // replaces the general pasteboard
let url = try Screenshot.save(frame, to: folder, appName: "Maps")
```

The PNG is tagged sRGB and has no alpha channel. Files are named like `Maps Screenshot 2026-03-01 at 14.05.09.png`, and a second one in the same second gets ` (2)`. The names are English with a 24 hour clock in every locale. `save` never replaces a file.

## Recording

```swift
let recorder = try WindowRecorder(
  url: CaptureName.recordingURL(in: folder, appName: "Maps"),
  width: 1080, height: 2400,
  onFailure: { error in /* update the menu, tell the user */ })

try recorder.append(frame, at: CACurrentMediaTime())
recorder.pause()
recorder.resume()
let summary = try await recorder.stop()  // url, duration, frameCount, droppedFrames
```

`RecordingOptions` picks `.h264` (the default) or `.hevc`, an optional average bit rate, and whether a hardware encoder is required. Initialization throws if it is required and this Mac has none for that codec and size.

`append` copies and may scale on the calling thread. Call it off the main thread. All methods are thread safe, and none of them waits for the encoder. Times are seconds on the `CACurrentMediaTime` clock, which stops while the Mac sleeps, so sleep is left out of the movie.

### Movie size

The size is fixed at start. Pass the guest's size in pixels. An odd width or height is rounded up, and the extra column or row is black.

A later frame of another size, after a resize or a rotation, is scaled to fit and centred on black. Its shape is kept. Nothing is cropped or stretched. A smaller frame is scaled up. An MP4 track can change size midway only with several sample descriptions, which many players and editors handle badly.

### Timeline

The movie has a variable frame rate. Each frame keeps its own time and stays up until the next one, so a still window adds only one sample an hour. The movie begins with the first frame. `stop` repeats the last picture 1/60 s before the end, which carries the movie to the stop time.

Paused time is left out. Frames appended while paused are not recorded, but the newest one is shown on `resume`.

### Back pressure

Only one frame waits for the encoder. A newer one replaces it and adds to `droppedFrames`. The waiting frame is retried every 5 ms, so the last change still reaches the movie when the guest goes quiet.

### Finishing

`stop` finishes the file and returns when it is written. Frames appended after `stop` was called are ignored, even while the encoder still has pictures to take. Releasing the recorder also finishes it, in the background and with no result. On `NSApplication.willTerminateNotification` the recorder finishes the file and blocks the main thread until it is written, including for a recorder released just before. It waits at most 10 s for each recording. A recording with no frames throws `noFrames` and leaves no file.

If the file is not finished after those 10 s, the app quits and the file stays as it is on disk. It has no proper end. It plays up to the last fragment that was written, as after a crash, and the pictures after that are lost. If no fragment was written yet, the file has no video and cannot be played. Nothing deletes or repairs it.

The movie is written in fragments, the first after 1 s and then every 10 s. After a writer error, such as a full disk, or a crash, the file plays up to the last fragment on disk. A fragment is written only as new samples arrive. After a writer error `onFailure` runs once, later frames are ignored, and `stop` throws the error.

## Wiring the window

### Where to tap frames

The taps belong in `Runtime/Graphics`, where both paths already hold a complete BGRA frame.

- Ring: `FramePresenter.encode(_:to:commands:)`, after `copyFrame` succeeds. `staging[slot].buffer.contents()` is opaque BGRA with `layout.bytesPerRow`.
- Surfaces: `SurfaceFrames.encode(to:commands:)`, after the slot is claimed and before `complete` can release it. The surface is `textures[frame.slot].iosurface`.

Both run on the render queue. Three cases need care.

- A still window sends nothing new, yet a screenshot or a new recording needs its picture. On the ring path, `render(force: true)` draws the last frame again and passes the tap. On the surface path it does not, because `SurfaceFrames.refresh` only asks the engine to resend a frame that never reached the screen. The window code has to keep a copy of the last surface frame it drew, or add a way to ask for that frame again.
- A hidden or covered window is not drawn, so these taps see nothing and the movie holds the last picture. To keep recording such a window, the frame has to be read when it is signalled, not when it is drawn.
- A new layout, `blank` or `releaseLayout` needs no call. The recorder keeps the last picture and fits the next size.

Stop the recorder in `DisplayWindow.windowWillClose`.

### Menu items

Add these to the File menu in `installMenus` (`macOS/Player/Emulatte.swift`), in the launcher branch where `library == nil`, and route them through `LauncherDelegate` to `DisplayWindow`.

| Item | Action | Enabled |
| --- | --- | --- |
| Save Screenshot | `Screenshot.save` to the chosen folder | A frame is showing |
| Copy Screenshot | `Screenshot.copy` | A frame is showing |
| Start Recording | `WindowRecorder.init` with `window.guestPixels` | A frame is showing and `isRecording` is not true |
| Stop Recording | `await recorder.stop()` | `isRecording` is true |

The window code chooses the folder. The Desktop matches the macOS default.

## Limits and defaults

| Setting | Value | Reason and effect |
| --- | --- | --- |
| Frame and movie edge | 16384 px | The largest texture on Apple silicon, as in the frame paths. Larger sizes are refused. |
| Waiting frames | 1 | Bounds memory. A slow encoder loses intermediate frames. |
| Retry interval | 5 ms | How soon a waiting frame is offered again. |
| Time resolution | 1/90000 s | Frame times are rounded to about 11 µs. |
| Longest sample | 1 h | A picture that stays up longer is written again. One sample of about 14 hours made the writer fail. |
| Closing frame length | 1/60 s | How long the repeated last picture lasts. |
| Fragment interval | 1 s, then 10 s | Apple's suggested values. Bounds what a crash loses while frames are arriving. |
| Bit rate | Unset | The encoder chooses. |
| Codec | H.264 | Plays widely. |
| Hardware encoder | Required | Initialization fails without one. |
| Frame reordering | Off | Samples are stored in display order. Files may be a little larger. |
| Wait when quitting | 10 s for each recording | An encoder that never recovers cannot stop the app from quitting. The file may lack its end. |
| App name in file names | 180 bytes | Keeps the name within the 255 byte file system limit. |

There is no frame rate ceiling and no cap on a recording's length or file size. The encoder has its own maximum picture size, which this library does not set. HEVC generally reaches larger sizes than H.264.

## Audio

Audio is not recorded. It would join as a second `AVAssetWriterInput`, added in `MovieFile.init` before `startWriting` and marked finished next to the video input in `seal`. Its sample buffers need times from `ticks(at:)` on the same clock, so that paused stretches drop out of both tracks. The source of the guest's audio samples is still open.
