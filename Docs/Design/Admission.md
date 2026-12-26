# Admit only our own programs to the engine and the guest

This is the design for authors of the engine, the guest service and the Mac app. The owner approved it on 26 December 2026. Nothing here is built yet. Engine statements come from the patches and the engine guide, because the unpatched upstream source is not in this repository. Check them there first.

## The problem

The engine listens on `control.sock` and `vsock.sock` in a private folder. The folder and socket modes keep other Mac accounts out. They do nothing against another program of the same Mac user, and the engine does not check who connects.

Such a program can send touches and keys through `control.sock`. Through `vsock.sock` it can use every guest operation, for example share screen text with `a11y.connect` before the person was asked. Whatever must hold against a program of the same user has to rest on the signed app, not on files in the person's folders.

## Decisions

- The release engine has no named sockets. The manager passes it connected sockets.
- Launchers get their connections from the manager, through a Mach service with a random name for each run, registered with `bootstrap_register`.
- Stage 1 ships before the new guest image. Until that image runs, launchers can still reach every guest operation.
- Development builds use the hardened runtime by default. A separate debug variant allows a debugger.
- `--diagnostics` asks the running app for live data.
- The names of the shared frame memory are a separate task afterwards.

## Who connects today

| Who | Started by | Control socket | Guest socket |
| --- | --- | --- | --- |
| Manager, `Emulatte` | The person, login or a launcher | Main connection and events ([RuntimeManager.swift](../../macOS/Player/RuntimeManager.swift)), update confirmation ([InstanceUpdates.swift](../../macOS/Player/InstanceUpdates.swift)), camera ([CameraSocket.swift](../../macOS/Player/CameraSocket.swift)), the Android System window | Everything, through [GuestSocket.swift](../../Shared/PlayerCore/GuestSocket.swift) |
| Launcher, `PlayerLauncher`. A copy of the manager's program with its own ad hoc signature | The Dock, the Finder or the manager | Input, surfaces and frame rates ([DisplayWindow.swift](../../macOS/Player/DisplayWindow.swift), [WindowStatus.swift](../../macOS/Player/WindowStatus.swift)), events ([WindowEvents.swift](../../macOS/Player/WindowEvents.swift)) | App list, displays, launch, density, typing, accessibility, clipboard, drops |
| Diagnostics in the app | The manager itself | Counters and events ([DiagnosticsBundle.swift](../../Shared/PlayerCore/DiagnosticsBundle.swift)) | App list and the Android log |
| `--diagnostics` and `--probe` | A shell, as a second `Emulatte` process | Counters and events, `--diagnostics` only | App list. `--probe` also reads displays |
| The engine | The manager | None | Its own `vsock.sock`, to ask Android to shut down |
| Acceptance runner, device suite and lab | A shell, `python3` | [protocol.py](../../Tests/Acceptance/protocol.py), [device_suite.py](../../Tests/Acceptance/device_suite.py), [lab.py](../../Tests/Acceptance/lab.py) | [protocol.py](../../Tests/Acceptance/protocol.py) |
| Surface probe | A shell or a test | [RealGuest.swift](../../Tests/SurfaceProbe/RealGuest.swift). Otherwise its own stand-in for the engine | None |
| Virtual window probe | A shell | None | A lab engine or a synthetic guest |
| Kernel check | A shell, `python3`, which also starts the engine | [check.py](../../Tests/KernelGuest/check.py) | [check.py](../../Tests/KernelGuest/check.py) |
| Virtual device gate, compatibility probe | A shell, `python3` | None | [gate2.py](../../Android/GuestService/vdm/gate2.py), [collect.py](../../Tests/Probe/collect.py) |
| Hosted window tests | The real manager and launchers with a Python stand-in for the engine | The stand-in's sockets, also from the Python driver | Same |

The opposite check exists already. The app and its launchers refuse an engine that the manager did not start ([EnginePeer.swift](../../Runtime/Engine/EnginePeer.swift)).

## Why checking the peer of a named socket is unsound

`LOCAL_PEERTOKEN` does not say who connected. In [Apple's kernel source](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.1.9/bsd/kern/uipc_usrreq.c#L900) it takes the process ID that last used the peer's socket and looks up that process's token at the time of the call. [Sending and receiving](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.1.9/bsd/kern/uipc_socket.c#L399) change that process ID.

This follows from the source and has not been tried. A hostile program connects, queues commands, leaves a copy of the descriptor in a second process and then runs `exec` on a genuine launcher. The engine's check sees genuine code and runs the queued commands. A Developer ID does not help.

A Mach message is different. The kernel puts the sender's audit token on each message. A later `exec` [changes the PID version](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.1.9/bsd/kern/kern_exec.c#L7099) in the token, so the token of the message no longer names the process. [SurfaceBroker.c](../../Runtime/FrameMemory/SurfaceBroker.c) already compares tokens this way.

A launcher has its own ad hoc hash and no team, also in a Developer ID release. A rule that asks for the manager's code or team therefore refuses every launcher.

## Overview

```text
manager --- standard input of the engine, one end of a socket pair --> engine
   |        records, each with one connected descriptor
   |
   +--- Mach service, random name for each run <--- launcher
            the reply carries one end of a private link
            the launcher asks for connections on that link
```

The manager makes a socket pair for every connection. It sends one end to the engine and keeps the other or gives it to a launcher. The bytes on a finished connection are the same as today.

## Stage 1: the channel to the engine

The manager passes `--connections-stdin` and one end of a `SOCK_STREAM` Unix socket pair as standard input. An engine that supports it lists the feature word `passed-connections`.

### Record

A record is 16 bytes and carries exactly one descriptor in `SCM_RIGHTS`, sent with one `sendmsg`. Numbers are little-endian.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Kind | 1 control, 2 guest |
| 2 | 1 | Role | 1 manager, 2 window |
| 3 | 1 | Display | See below |
| 4 | 4 | Reserved | 0 |
| 8 | 8 | ID | Chosen by the manager, never 0 and never repeated in one run |

The display is the physical panel number, which is also the number of the lease. Android's own display IDs can change and never go here.

| Kind and role | Display |
| --- | --- |
| Manager, either kind | 255 |
| Window, control | 1 to 15, from its lease |
| Window, guest | 1 to 15 once the window holds its lease. 255 before that |

The engine answers every record with 16 bytes on the same channel.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Result | 0 accepted, 1 unknown version, 2 bad kind, role or display, 3 no descriptor or more than one, 4 no resources |
| 2 | 6 | Reserved | 0 |
| 8 | 8 | ID | From the record |

- The manager keeps its copy of the descriptor until the answer arrives, then closes it. A descriptor in flight then always has an owner.
- Set close-on-exec on every received descriptor at once. Close every descriptor of a refused record, including extra ones.
- A stream can split a record. Read exactly 16 bytes for each record, and accept the descriptor with any part of it. Rights that arrive with more than one part count as more than one descriptor.
- After results 1 to 3 the channel stays usable, because the length is fixed. A channel that ends inside a record counts as closed.
- The answer must not wait for the new connection to do anything. A slow window must not hold up the others.

### Engine

1. Read records and hand each descriptor to the code that serves an accepted connection today.
2. Keep the role and display with the connection. The client can't change them.
3. Enforce [the roles](#roles) before a command runs. A refused command gets `error not allowed` and the connection stays open.
4. For a guest connection, read the `CONNECT <port>` line as now, ignore its number and choose the port from the role. On a connection to port 5702, first write the display from the record as one unsigned byte, exactly once and before anything from the client. Never take that byte from the client. Port 5701 gets no such byte.
5. Ask Android to shut down over a guest connection made inside the process. `vsock.sock` will be gone.
6. When the channel closes, close every passed connection first and then begin the existing shutdown.
7. In a `harden` patch, remove both listeners from `avo-vmm` and refuse to start a guest without `--connections-stdin`. Remove the paths for connections that the guest starts, such as `vsock.sock_<port>`, after checking upstream for users. `avo-vmm-dev` keeps its named sockets.
8. Add the word, the flag and the refusal to [contract.json](../../Tools/Engine/contract.json) and the engine guide.

`surface-enable` and the event stream read the window's process from the peer token. With a passed socket this still works, because the launcher has just sent the command and the manager has closed its copy. Test it. It decides who gets the surfaces, not who may connect.

## Roles

A manager connection may use every command. A window connection may use these.

| Command | For a window |
| --- | --- |
| `features` | Yes |
| `stats` | Yes. The frame rate line reads it |
| `subscribe none` | Yes. It carries surface offers and the pause state |
| `subscribe <display>` | Its own display only |
| `subscribe` with no word | No. It covers every display |
| `display <display> ...` and `display <display> off` | Its own display only |
| `touch <display> ...` | Its own display only |
| `key`, `gamepad`, `motion` | Yes. Android has one keyboard, gamepad and set of sensors for all displays |
| `surface-enable`, `surface-accept`, `surface-fallback`, `surface-refresh`, `surface-release` | Its own display only |
| `camera`, `cellular`, `location`, `microphone`, `network`, `pause`, `resume`, `shake`, `snapshot`, `swipe`, `tap`, `update-confirm` | No |
| Any command added later | No, until this table says so |

`key` is the weak point. A launcher that is taken over can still type into whatever Android shows.

## Stage 1: the Mach service

### Manager

1. For each run, make a name `org.local.emulatte.connections.<random UUID>` and register it with `bootstrap_register`. Write the name into `Session.json`. Launchers stop using the runtime folder as an address. A changed name can only lead to a refusal.
2. Receive messages of one fixed size, with the audit trailer. Drop anything else and release its rights, as [SurfaceBroker.c](../../Runtime/FrameMemory/SurfaceBroker.c) does.
3. Take the audit token from the trailer, never from the message. Refuse another effective user.
4. Get the running code with `SecCodeCopyGuestWithAttributes` and `kSecGuestAttributeAudit`. Today's launcher check uses the process ID. Keep the rest of it: the bundle is in its place, every file is what this app would write, and the running code has that bundle's hash.
5. Read the launcher's Android instance from the checked bundle. Refuse one that does not belong to the running instance.
6. Make a socket pair for the private link. Answer on the reply port from the message with one end of it, wrapped with `fileport_makeport`.
7. Close the link and every connection made through it when the launcher exits.
8. Run the checks off the main thread. They read whole files.

The message has a version, a kind and a reply port. Kind 1 asks for a link. Kind 2 is for `--diagnostics` and is answered with data only, never with a connection. It is accepted only from a process that runs the manager's own code.

`fileport_makeport` appears to have no public documentation. Prove it first, on every supported macOS version. If it fails, stop and report, because the alternative is XPC with a `launchd` service.

### Private link

The launcher asks with 16 bytes: version 1, kind as in the engine's record, display, five zero bytes and an ID. The manager answers in the engine's answer format, with the connected descriptor attached if the result is 0. Result 5 means that Android is not ready.

- The manager sets the role to window. The request has no field for it.
- The guest answers one request on each connection. A launcher asks for a fresh descriptor for every request and never keeps one for later.
- A guest request with display 255 is for the time before the lease. It gives access to `list` and `displays` only, and that connection never gains more.
- A guest request with display 1 to 15 needs the same lease check as a control connection.
- For a control connection the manager checks that the launcher holds the lease of that display ([SessionRecord.swift](../../Shared/PlayerCore/SessionRecord.swift)). The first accepted display is the only one for this link.
- When the lease ends, the manager closes all of the window's connections, and only then lets another window use that number. Otherwise an old connection could reach the next window's app.
- If the image does not list the feature word `window-port`, the manager asks the engine for a guest connection with the manager role, and reports the missing isolation in diagnostics. It learns the word over its own connection. The missing word is the only reason. A connection that fails on an image with the word is an error, and never a reason to use the full port.

### Launcher

1. Look up the name from the session record, send the request and wait for the answer.
2. Check the audit token of the answer against `PlayerManager` in its own `Info.plist`. Refuse anything else.
3. Trust descriptors because they came over that link. The parent check in `EnginePeer` would see the manager, which made the pair.
4. Read the engine's token for surface handoffs after the engine's first reply. [LineSocket.swift](../../Runtime/Engine/LineSocket.swift) reads it at connect, when it would name the manager. The update confirmation compares these tokens too.

Never use a ticket that a launcher presents on a named socket. A program in the middle could pass it on.

### Rest of the Mac app

1. Add one type that returns a connected descriptor, with one form for the manager and one for a launcher. Use it in `LineSocket`, `GuestSocket` and `CameraSocket` in place of paths.
2. Make the pair before the engine starts, pass one end as standard input and mark the other close-on-exec.
3. Remove `--probe` from release builds. `--diagnostics` sends kind 2 and collects only files if the app is not running or does not answer.
4. Sign with the hardened runtime in [build-macos.sh](../../Tools/build-macos.sh). Without it a `DYLD_` variable can load code into the manager. The debug variant leaves it out, allows a debugger and says so in the Runtime page. Its launchers are its own, because they name the exact build that made them.
5. Attaching to a running engine stays a development feature for `avo-vmm-dev` and the lab starter.

## Guest service

The Mac side closes the hole without a guest change. The split limits what a launcher can do if Android content takes it over.

1. Listen on vsock port 5702 as well as 5701, with the same check that the peer is the host.
2. On port 5702 read one byte before the request. 255 allows `list` and `displays`. 1 to 15 is the panel that every later check uses. Any other value is refused.
3. Keep the port and panel with the connection. Refuse an operation that the port does not allow with an error and no `code`, before reading its arguments.
4. List `window-port` in the features of `image.info` on port 5701.
5. Record which operations each port allows in [protocol.json](../../Android/GuestService/protocol.json), so both sides test the same list.

| Port 5702 allows | Used for |
| --- | --- |
| `list`, `displays` | Finding the app and a free panel. The only two before the lease |
| `displays.watch`, `display.density`, `launch` | Opening and sizing the window |
| `text.attach` | Typing |
| `clipboard.get`, `clipboard.set` | The Edit menu's copy commands |
| `content.offer`, `file.import` | Drops |
| `a11y.watch`, `a11y.action` | VoiceOver, with the grant that the manager made |

These twelve apply to the window's own panel. The clipboard and Downloads belong to all of Android, so a lease does not make them private.

Everything else is refused there, including `a11y.status`, `a11y.connect`, `install`, `shutdown`, notifications, settings, folders, `clipboard.watch` and the virtual device operations. Port 5701 keeps every operation.

## Tests and tools

- **Lab with a real guest.** Add a starter under `Tests/Acceptance`. It starts the engine, holds the channel and opens private named sockets, which it serves with manager connections. The runner, the probes and the checks keep their `--runtime` argument. The engine needs no switch for it, because the starter is its parent.
- **Hosted window tests.** The Python engine reads the same channel. It also opens named sockets of its own for the driver. That code never ships.
- **Unit tests.** Pass socket pairs directly.
- **Release check.** [verify.sh](../../Tools/Release/verify.sh) fails if `avo-vmm` lacks `passed-connections`.

### Cases to cover

1. A separate program of the same user finds no socket in the runtime folder and gets nothing from the Mach service.
2. A program sends the Mach request and then runs `exec` on a genuine launcher. The manager refuses it.
3. The manager refuses a launcher with one changed byte, an extra entitlement or a wrong location.
4. A window connection is refused another display, `pause`, `microphone`, `update-confirm` and plain `subscribe`. It may use `stats` and `subscribe none`.
5. A window connection that writes `CONNECT 5701` reaches only port 5702 on an image with `window-port`. The first byte the guest reads is the manager's, whatever the client sends. A failure there never leads to port 5701.
6. Killing the manager closes every launcher connection, and Android still shuts down cleanly.
7. Bad records, split records, missing or extra descriptors and a full queue leak no descriptor and do not hold up other windows.
8. Surfaces work over passed descriptors, also after a launcher restarts. A new window on the same panel gets nothing from the old window's connections.
9. The launcher refuses an answer from a process that is not its manager.
10. The engine's child processes and `codesign` do not inherit the channel or a passed descriptor.

## Order of work

The engine can start with the channel and roles, and the guest with the second port. Neither waits for the other. The Mac side starts with the `fileport_makeport` proof. The `harden` patch that removes the listeners lands last, together with the Mac side, because an older app can't use that engine.

## Stage 2: with the Developer ID

- Check the manager by team and identifier. `CodeSignature.requirement` in [LauncherTools.swift](../../Runtime/Launchers/LauncherTools.swift) already builds the text.
- Keep checking launchers by exact hash. They have no team.
- Add a [parent launch constraint](https://developer.apple.com/documentation/security/defining-launch-environment-and-library-constraints) to the release engine, so that only the signed app can start it. Test it on every supported macOS version. The lab starter then needs an ad hoc engine.
- Confirm that the release manager and engine have the hardened runtime, library validation and no `get-task-allow`.
- Consider XPC with a `launchd` service in place of the deprecated `bootstrap_register`.

## Risks

- **Frame memory stays readable.** Ring names follow a pattern with the engine's process ID, so a program of the same user can probably open them. This design protects input and guest operations, not pixels. The separate task covers it.
- **Another program can start the engine.** While the app is closed, it can run a genuine engine on the person's instance and own the channel. Stage 2 covers our signed engine. Nothing here protects the disk files.
- **Code injected into our own process** has all its rights. The hardened runtime is the defence.
- **`Process` and inherited descriptors.** Only the three standard ones should reach the engine. Case 10 has to prove it.
- **Development builds stay weaker.** Anyone can make an ad hoc signature, and a program that the person can write can be replaced before it starts.
- **System permissions.** A program with the Accessibility permission can still drive our windows.
