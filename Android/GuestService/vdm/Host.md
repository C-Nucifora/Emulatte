# Virtual window protocol v1

Send `image.info` and check for `vdm` in the reply’s `image.features` array on integrated images. Without the option, expect `unknown operation` and keep physical displays. The gate update on older images changes no feature word.

The Mac owns one control stream per VM. The engine opens one frame stream per window generation. Both are clients of the existing host-only guest service. No scanout, HWC mode or virtio input port belongs to a virtual window. Keep Android System on display 0 for unlock, association prompts and apps that need a physical display.

## Mac window probe

Run the SwiftPM test executable from the repository root on macOS with Python 3 available.

```sh
swift run VirtualWindowProbe --check
swift run VirtualWindowProbe --simulate
```

Both commands start a private synthetic guest. The first draws offscreen and checks pixel order and orientation. The second brings two AppKit windows forward. Lime resizes while Plum keeps keyboard focus. The probe then clicks off-centre in Lime, holds a key and returns to Plum before closing Lime. Both commands check the coordinates and the release of the held key on the correct display. The synthetic test fails after 60 seconds.

For a supervised test, start a disposable [VDM lab image](Gate2.md#lab-image-with-virtual-windows) and finish the other controller's session. Set RUNTIME to the absolute path of your private engine socket directory. Install the two example apps or substitute launcher packages from this guest.

```sh
swift run VirtualWindowProbe --runtime "$RUNTIME" net.gsantner.markor org.cromite.cromite
```

Keep Android System visible for consent. There is no consent timeout. If a package has several launchers, append a slash and the full activity class name. Click inside the picture before typing or scrolling, including after switching windows. Right-click inside the picture or press Command-[ for Android Back. Escape sends Escape. Drag a window edge, try full screen and close each window separately. Command-Q disconnects the session. A lost connection clears both pictures.

The probe reads CPU frames directly over the engine socket. It saves no images and makes no change to the app's display settings. A synthetic pass does not verify Android placement, physical keyboard input, protected content or GPU presentation.

## Transport and identity

Connect to `<runtime>/vsock.sock` for each stream, send ASCII `CONNECT 5701\n` and read `OK <decimal port>\n`. Direct VMM clients can connect to guest port 5701 instead. This reuses the CID 2 check and existing SELinux policy. Separate sockets keep a stalled frame copy out of the input and event stream.

Use a big-endian unsigned 32-bit byte length followed by UTF-8 JSON, with the existing 1 MiB guest request bound. Every object in either direction carries integer `v: 1`. Only CPU pixels follow a JSON frame as unframed bytes. Read exactly the indicated counts. Never half-close. Treat a partial message as a failed connection.

| Field | Meaning |
| --- | --- |
| `session` | Opaque UUID string issued at device creation. Scopes all other identifiers. |
| `window` | Mac-assigned signed 64-bit integer. Keep its full precision. Zero and values above 15 work. Unique among live windows. |
| `display` | Android display ID for diagnostics. It can change after a reopen. |
| `generation` | Guest-issued positive signed 64-bit integer. Changes on every open and resize. Gaps are valid. |
| `request` | Mac-assigned signed 64-bit integer unique among pending commands. |
| `sequence` | Positive signed 64-bit integer increasing within one generation, including across frame reattachments. |

Use native integer JSON decoding. Keep session, window and generation together even if a pool slot, resource handle, display ID or sequence appears unique.

## Mac control stream

Send `{"v":1,"op":"vdm.session"}`. A second controller gets `ok:false`. While Android is locked, a new control or frame stream gets `{"v":1,"ok":false,"error":"locked","code":"locked"}` and then EOF. The guest may send `{"v":1,"ok":true,"event":"pending"}` while Android shows the companion confirmation on display 0. Keep Android System visible. Wait for `ready` before sending commands. Refusal ends the session. Only `locked` calls for an unlock. Wake display 0 for `display asleep`. Treat `unavailable` as a failed access check. A background user, a secure lock or display 0 sleeping can end all streams even while the virtual displays are awake. Clear the last displayed picture on disconnect.

```json
{"v":1,"ok":true,"event":"ready","session":"e65c1ce5-40eb-4562-8717-9967dff190b8","association":12,"device":3}
```

Keep this connection open. The guest applies commands serially and sends one reply per command in order. Read continuously. Events interleave with replies and have `event` instead of `request`. Input commands can be pipelined. Each command has `v`, `op`, `request` and the fields below. Every window command except open also includes the current `window` and `generation`.

| Operation | Additional fields and effect |
| --- | --- |
| `vdm.open` | `window`, `package`, `width`, `height`, `density`, `mode`, `ime`. Creates an empty trusted display with dedicated keyboard and touchscreen. Use positive int32 pixels and DPI. Mode is `gpu` or `cpu`. |
| `vdm.launch` | `activity` from the existing `list` operation, for the package given at open. Requires an exported launcher. Requests a new task. |
| `vdm.replay` | `ticket` from a blocked event. Use a different, newly opened window for the target package. Sends the original one-shot IntentSender with the destination display. |
| `vdm.dismiss` | Only `ticket`, no window or generation. Discards an unwanted replay. |
| `vdm.touch` | `action` is `down`, `move`, `up` or `cancel`. Android pointer ID `pointer` is 0 through 15 per touchscreen. Integers `x`, `y` are physical pixels from the top left, inside the current buffer. Include coordinates for cancel. |
| `vdm.key` | `action` is `down` or `up`. Integer `keyCode` is an Android KeyEvent code, e.g. 29 for A, 4 for Back. Send modifiers separately. |
| `vdm.ime` | `ime` is `local`, `hide` or `fallback` for the default display. The same strings apply at open. |
| `vdm.resize` | `width`, `height`, `density`. Keeps the display, task, input devices, package and mode. Replaces the image reader. |
| `vdm.close` | Releases input devices and display, destroys its content, invalidates its tickets and retires its reader. |

```json
{"v":1,"op":"vdm.open","request":1,"window":42,"package":"net.gsantner.markor","width":1080,"height":1920,"density":420,"mode":"gpu","ime":"hide"}
{"v":1,"ok":true,"request":1,"window":42,"generation":7,"display":19}
{"v":1,"op":"vdm.touch","request":2,"window":42,"generation":7,"pointer":0,"action":"down","x":43,"y":95}
{"v":1,"ok":true,"request":2,"window":42,"generation":7,"display":19}
```

Every successful window reply has the four identifying fields shown above. Resize replies identify the new generation. Dismiss replies have only `v`, `ok` and `request`. A rejected command returns `{"v":1,"ok":false,"request":2,"error":"IllegalArgumentException"}`, for example on stale generation. The error string is diagnostic. On userdebug and eng builds a failed command or session also carries `detail`, the framework's message for the failure. Never show `detail` to a user. Discard stale input. Invalid framing, version or request ID can end the stream. An error without a request ID is terminal.

Map Cocoa points through the displayed content rectangle, removing any borders and flipping Y if needed. Send down before move and balance with up or cancel. Release held keys and contacts on focus loss, before resize and before pause. The guest scales touches to the axes originally registered with Android and reports full pressure for down and move. A successful input reply confirms submission to the virtual device. Android can still log a rejected event. Launch success means the framework call returned. Confirm placement with `top` and a frame.

### Events

All window events carry `v`, `ok:true`, `event`, `window`, `generation` and `display`. Ignore stale events.

- `top` adds `package` and `activity` for user 0. Use it to confirm the target. Android may reuse existing single-task activities.
- `empty` asks the Mac to close the window. Send `vdm.close` once. An empty display otherwise stays allocated.
- `stopped` means Android removed the display. Drop the window and retire its pool without a second close.
- `blocked` adds target `package`, `activity` and sometimes a `ticket` string. For a permitted split, open the destination, attach its frame consumer, then replay. Otherwise dismiss the ticket. Tickets expire on source close or session loss and are consumed on a matching replay attempt. The guest keeps the newest 32 tickets of a source window. The framework may cancel an earlier sender when another launch replaces it. Never reconstruct intents from a package name or copy URI grants.

```json
{"v":1,"ok":true,"event":"blocked","window":42,"generation":7,"display":19,"package":"org.cromite.cromite","activity":"example.Browser","ticket":"30a45d9b-f023-416e-aa45-b35577d01bfe"}
{"v":1,"op":"vdm.replay","request":5,"window":43,"generation":8,"ticket":"30a45d9b-f023-416e-aa45-b35577d01bfe"}
```

No ticket means no replay. A caller waiting for a result already got cancellation. The permission controller, Android intent resolver and system document pickers are exempt so they can return results in place. The policy allows the window package across tasks. It cannot force a separate window for each task of that same package.

After the Mac probe presents the requested app, it can show Android 17's permission prompt, chooser, resolver or document picker. It checks the [exact components](../../../Shared/PlayerCore/VirtualWindowCoordinator.swift). Switching to or from a helper releases held input and clears the picture. Wait for the next frame to draw and click inside it before typing. A prompt that arrives before the app's first picture, or an unexpected package, leaves the window blank until the app returns and draws again.

Activity events and frames arrive on separate sockets. A frame carries a window and generation but no activity identity. Keep the probe in the lab and leave capture disabled.

## Engine frame stream

After open or resize, connect on a fresh socket. Pass the session UUID and the returned window and generation. Only one consumer can attach at a time. There is no polling command.

```json
{"v":1,"op":"vdm.frames","session":"e65c1ce5-40eb-4562-8717-9967dff190b8","window":42,"generation":7}
{"v":1,"ok":true,"event":"ready","window":42,"generation":7}
{"v":1,"ok":true,"event":"FRAME","window":42,"generation":7,"sequence":1,"resource":312,"width":1080,"height":1920,"format":"RGBA8888","bytes":0}
{"v":1,"op":"vdm.release","window":42,"generation":7,"sequence":1}
```

`vdm.release` is the RELEASE message. There is no acknowledgement of the release. Wait for the next FRAME or EOF. The guest waits on the producer fence. It holds one acquired AImage through matching release and replaces an unsent pending image with the newest available. Four reader slots allow two temporary acquisitions during this process. Stale release tuples do not free a newer image. There is no release timeout.

- In `gpu` mode, `resource` is a nonzero unsigned 32-bit virtio-gpu resource handle, `bytes` is zero. Resolve the handle against the active VM's gfxstream ColorBuffer table on the renderer thread. Validate size and format. Retain the ColorBuffer until the read completes. Do not wait for a scanout or RESOURCE_FLUSH. For initial readback the engine needs the Avo read-color-buffer export or equivalent, absent from the current renderer build. A later direct Vulkan copy must wait for GPU completion before release.
- In `cpu` mode, `resource` is zero. Read exactly `bytes = width * height * 4` raw bytes immediately after the JSON frame. The guest locks the buffer and removes row padding. Pixels run left to right, top row first, in R G B A byte order. Use checked arithmetic. Validate dimensions against the bound pool before allocating or copying. CPU mode needs no ColorBuffer lookup in the engine. The guest's lock still asks the virtio-gpu device to transfer the rendered buffer from the host, so a blank CPU frame points at that transfer.
- Release after the last source read, including any asynchronous GPU use. For a dropped frame, consume its entire CPU payload and release without presenting. A private completed copy can outlive RELEASE. Never let a slow Metal presentation hold a guest buffer unnecessarily.
- A frame error has `ok:false`, `error` and optionally a negative `code`. Codes -2, -3, -4 and -5 mean acquisition, mismatched buffer layout, GPU import and CPU lock failure respectively. The stream ends. A host lookup failure also requires release. Report the failure to the Mac and close and reopen in CPU mode if GPU import or lookup failed. A reader's usage flags cannot change in place.

## Questions for the engine

The gate can read a nonzero resource number. It cannot prove the renderer can use it. Does the active backend expose a Goldfish host handle or a virtio resource ID to the engine? In which device and context can the engine resolve it? Which fence or completion signal proves the final host read is over before `vdm.release`? How will the renderer drain outstanding reads if the guest closes a stream at lock or resize? Confirm these points with a known pattern before enabling GPU presentation. CPU frames are the reference.

## Mac and engine handoff

The following is the proposed local interface for the host implementers. The guest implements only the vsock messages above. Carry dictionaries on a private per-VM XPC connection between the window owner and renderer. Use string `op`, string `session`, signed int64 `window` and `generation` on all messages. Slot and sequence are int64. Use IOSurface XPC objects, never a global numeric surface ID.

| Direction and op | Fields and ownership |
| --- | --- |
| Mac to engine `bind` | `mode`, `width`, `height` and nonempty `surfaces` array. Zero-based index is the slot. Mac owns the pool and gives the engine write access to all slots. |
| Engine to Mac `bound` | No extra fields. The engine validated and retained the surfaces and received frame-stream ready. The Mac can launch or replay now. |
| Engine to Mac `present` | `slot`, `sequence`. Copy has completed. Ownership passes to the Mac. |
| Mac to engine `free` | Same slot and sequence, after Metal's last read or a drop. Engine can write that slot again. Ignore stale frees. |
| Mac to engine `retire` | Stop submitting copies. Drain outstanding reads and guest releases, close the frame socket and drop engine references. |
| Engine to Mac `retired` | No outstanding engine work for this pool. The Mac can destroy it after local readers finish. |
| Engine to Mac `error` | String `error`. Stop presenting this generation and retire it. |

Use single-plane BGRA8 IOSurfaces at the requested pixel size. Respect the actual IOSurface row pitch. Swizzle RGBA to BGRA once, present opaque and check orientation against a known test pattern. Pick a free slot. If none is free, release the incoming frame without copying. Skip obsolete presents but return their slots. A disconnected host peer must quiesce outstanding GPU work before disposing of its own references.

## Transitions

1. On resize, finish the current input gesture, send `vdm.resize` and wait for the reply before sending more input. Keep the last completed image visible. Bind a new pool on success and retire the old pool. Drain any late old-generation FRAME on its own socket, including its RELEASE. The guest keeps that reader alive until release or disconnect. A failed resize has no new generation. Check the old display before retrying.
2. On close, retire the pool and close the display. The order of the final FRAME and control acknowledgement across sockets is unspecified. Closing a frame socket abandons the lease, so first stop all reads of guest buffers. An unexpected frame disconnect permits reattach to the current generation. A static app might not redraw until a resize.
3. On VM pause, stop input and finish renderer reads. Release received frames before pausing when possible. Keep sockets, pool identities and pending acknowledgements. Pause freezes the guest and has no timeout. Resume reading the same streams, send any owed release once and wait for current content. On transport loss follow restart handling.
4. Closing control tears down the device and ends every frame stream of the session, including one that waits for a release. Screen off, user switch or a failed unlock check can also end streams. Blank sensitive content and drain frame connections. On service restart or control EOF discard the session, tickets, pending commands and display IDs. Cancel old renderer work. A VM restart also invalidates every resource handle. After unlock create a new session, reopen desired windows and relaunch explicitly. Never replay old input or tickets into a new session.
