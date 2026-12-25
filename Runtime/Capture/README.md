# Window capture

`WindowCapture` saves screenshots of a window and records it to an `.mp4` file. Each app window uses it through `WindowCaptures` in `macOS/Player`.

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

## How a window uses it

`DisplayWindow` owns one `WindowCaptures`. Each app's File menu has Save Screenshot, Copy Screenshot and Start Recording, which reads Stop Recording while one runs. They are enabled while a frame is showing. The Android System window has none of them. Files go to the Desktop.

### Where the frames come from

`Runtime/Graphics` lends whole BGRA frames on its render queue, and knows nothing of this library.

- `FrameDisplayView.onFrame` gets each frame as it is drawn. On the ring path that is the presenter's staging buffer after the copy. On the surface path it is the slot just handed to Metal, which stays lent to the pool until that command completes. A recording appends every one.
- `FrameDisplayView.lendStill` lends one whole frame for a screenshot. On the ring path it is a checked copy. On the surface path it asks the producer for the picture again and lends that frame as it is drawn. If none comes within 250 ms, or nobody can see the window, it lends the last slot drawn.
- `FrameDisplayView.lendNewestFrame` lends the newest frame at once. A recording starts with it, so a still window is recorded too. On the surface path it is the slot that waits for a draw, or else the last one drawn.

A slot that was drawn and released has gone back to the producer, which takes the first free slot for its next frame. That is often the same one. So the first picture of a recording, and the still under the controls editor, can mix two frames while an app draws. Screenshots of a window that can be seen and frames taken through `onFrame` cannot.

### What a recording holds

- The movie has the display's size at the start. `WindowCaptures` passes `InputView.sourceSize`.
- A window that is covered, minimized or hidden is not drawn, so `onFrame` sends nothing. The movie holds the last picture until the window is drawn again. That is true on both frame paths.
- While Android is paused the recorder is paused, so that time is left out.
- The window's title shows `Recording 0:12` on the line below it.

### How a recording ends

Stop Recording finishes the file and shows it in the Finder. A writer error stops the recording and shows an alert. Closing the window, Android stopping and quitting all stop the recording without a word. The launcher quits right after, and the recorder's own `willTerminate` handler then holds the quit until the file is written, for 10 s at most.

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
