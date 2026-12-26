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
- `--diagnostics` asks the running app for live data in a development build only. In every other build the command line reads files and asks nobody.
- The names of the shared frame memory are a separate task afterwards.
- A window gets no guest connection before it holds a panel. The manager checks the app and the free panels itself.
- The manager launches apps and delivers drops. A window can do neither.
- The clipboard stays shared by all of Android in this stage.

## Who connects today

| Who | Started by | Control socket | Guest socket |
| --- | --- | --- | --- |
| Manager, `Emulatte` | The person, login or a launcher | Main connection and events ([RuntimeManager.swift](../../macOS/Player/RuntimeManager.swift)), update confirmation ([InstanceUpdates.swift](../../macOS/Player/InstanceUpdates.swift)), camera ([CameraSocket.swift](../../macOS/Player/CameraSocket.swift)), the Android System window | Everything, through [GuestSocket.swift](../../Shared/PlayerCore/GuestSocket.swift) |
| Launcher, `PlayerLauncher`. A copy of the manager's program with its own ad hoc signature | The Dock, the Finder or the manager | Input, surfaces and frame rates ([DisplayWindow.swift](../../macOS/Player/DisplayWindow.swift), [WindowStatus.swift](../../macOS/Player/WindowStatus.swift)), events ([WindowEvents.swift](../../macOS/Player/WindowEvents.swift)) | App list, displays, launch, density, typing, accessibility, clipboard, drops |
| Diagnostics in the app | The manager itself | Counters and events ([DiagnosticsBundle.swift](../../Shared/PlayerCore/DiagnosticsBundle.swift)) | App list and the Android log |
| `--diagnostics` and `--probe` | A shell, as a second `Emulatte` process | Counters and events, `--diagnostics` in a development build only | App list. `--probe` also reads displays |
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

A record is 16 bytes, sent with one `sendmsg`. A connection record carries exactly one descriptor in `SCM_RIGHTS`. The record that ends a window carries none. Numbers are little-endian.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Kind | 1 control, 2 guest, 3 end a window |
| 2 | 1 | Role | 1 manager, 2 window |
| 3 | 1 | Display | See below |
| 4 | 4 | Lease | For a window the number of its lease, from 1. For the manager 0 |
| 8 | 8 | ID | Chosen by the manager, never 0 and never repeated in one run |

The display is the physical panel number, which is also the number of the lease. Android's own display IDs can change and never go here.

| Kind and role | Display |
| --- | --- |
| Manager, either kind | 255 |
| Window, control | 1 to 15, from its lease |
| Window, guest | 1 to 15, from its lease |
| End a window, with the window role | 1 to 15 |

Any other value is refused with result 2. There is no value for a window without a panel.

The manager numbers the leases. One counter covers all panels in a run, and every new lease gets the next number. A record names the lease and not only the panel, because the engine otherwise can't tell a late request of the old window from one of the next window. The version of the format stays 1, because nothing that uses it has shipped.

The engine answers every record with 16 bytes on the same channel.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 1 |
| 1 | 1 | Result | 0 accepted, 1 unknown version, 2 fields that don't go together, such as a window without a lease number, 3 wrong number or kind of descriptors, 4 no room, also when this window has 32 guest connections open, 5 the lease is over |
| 2 | 6 | Reserved | 0 |
| 8 | 8 | ID | From the record |

- The manager keeps its copy of the descriptor until the answer arrives, then closes it. A descriptor in flight then always has an owner.
- Set close-on-exec on every received descriptor at once. Close every descriptor of a refused record, including extra ones.
- A stream can split a record. Read exactly 16 bytes for each record, and accept the descriptor with any part of it. Rights that arrive with more than one part count as more than one descriptor.
- After results 1 to 3 the channel stays usable, because the length is fixed. A channel that ends inside a record counts as closed.
- The first answer comes only after the engine has set up Android's devices. That can take long and is no failure. Never wait for an answer on the app's main thread.
- The answer must not wait for the new connection to do anything. A slow window must not hold up the others.

#### End a window

The manager can't close a window's connections itself. The engine has one end and the launcher the other. A record of kind 3 names the panel and the lease. The engine closes every control and guest connection of that lease and of earlier ones of the panel, both ways, including the streams to Android. It answers 0 once all of them have ended, also if there was nothing to close. From then on it refuses a record with that lease or an earlier one with result 5.

If the manager forgets the record, the first one with a higher lease number for that panel does the same.

#### Unplug with a lease (request to the engine)

Not built. `display <n> off` could name the lease, as in `display <n> off lease <number>`. The engine would do nothing, and say so, if that panel already belongs to a later lease. The same goes for releasing its touches. The manager would then not have to wait for an unplug before the next window gets the panel, and a stalled command would cost no panel.

### Engine

1. Read records and hand each descriptor to the code that serves an accepted connection today.
2. Keep the role and display with the connection. The client can't change them.
3. Enforce [the roles](#roles) before a command runs. A refused command gets `error not allowed` and the connection stays open.
4. For a guest connection, read the `CONNECT <port>` line as now, ignore its number and choose the port from the role. On a connection to port 5702, first write the display from the record as one unsigned byte, exactly once and before anything from the client. Never take that byte from the client. Port 5701 gets no such byte. If port 5702 can't be reached, end the connection. Never try 5701 instead.
5. Ask Android to shut down over a guest connection made inside the process. `vsock.sock` will be gone.
6. Allow 32 open guest connections for each window. Refuse the next one with result 4 and close its descriptor.
7. When the channel closes, close every passed connection first and then begin the existing shutdown.
8. In a `harden` patch, remove both listeners from `avo-vmm` and refuse to start a guest without `--connections-stdin`. Remove the paths for connections that the guest starts, such as `vsock.sock_<port>`, after checking upstream for users. `avo-vmm-dev` keeps its named sockets.
9. Add the word, the flag and the refusal to [contract.json](../../Tools/Engine/contract.json) and the engine guide.

`surface-enable` and the event stream read the window's process from the peer token. With a passed socket this still works, because the launcher has just sent the command and the manager has closed its copy. Test it. It decides who gets the surfaces, not who may connect.

## Roles

A manager connection may use every command. A window connection may use these.

| Command | For a window |
| --- | --- |
| `features` | Yes |
| `stats` | Yes. The frame rate line reads it |
| `subscribe none` | Yes. It carries `paused` and `resumed`. Surface offers come on the stream for the display |
| `subscribe <display>` | Its own display only |
| `subscribe` with no word | No. It covers every display |
| `display <display> ...` and `display <display> off` | Its own display only |
| `touch <display> ...` | Its own display only |
| `key`, `gamepad`, `motion` | Yes. Android has one keyboard, gamepad and set of sensors for all displays |
| `surface-enable`, `surface-accept`, `surface-fallback`, `surface-refresh`, `surface-release` | Its own display only |
| `camera`, `cellular`, `location`, `microphone`, `network`, `pause`, `resume`, `shake`, `snapshot`, `swipe`, `tap`, `update-confirm` | No |
| Any command added later | No, until this table says so |

A window's event stream carries only `frames`, `frame` and `frames-off` for its own display, `surfaces` and `surface` for its own process, and `paused` and `resumed`. Events about the microphone, the camera, sound, the GPU, milestones and the disk are for the manager. An event added later stays out until it is listed here. The Window menu's sound commands go through the manager.

`key` is the weak point. A launcher that is taken over can still type into whatever Android shows.

## Stage 1: the Mach service

### Manager

1. For each run, make a name `org.local.emulatte.connections.<random UUID>` and register it with `bootstrap_register`. Write the name into `Session.json`. Launchers stop using the runtime folder as an address. A changed name can only lead to a refusal.
2. Receive messages of one fixed size, with the audit trailer. Drop anything else and release its rights, as [SurfaceBroker.c](../../Runtime/FrameMemory/SurfaceBroker.c) does.
3. Take the audit token from the trailer, never from the message. Refuse another effective user.
4. Get the running code with `SecCodeCopyGuestWithAttributes` and `kSecGuestAttributeAudit`. Today's launcher check uses the process ID. Keep the rest of it: the bundle is in its place, every file is what this app would write, and the running code has that bundle's hash.
5. Read the launcher's Android instance from the checked bundle. Refuse one that does not belong to the running instance.
6. Make a socket pair for the private link. Answer on the reply port from the message with one end of it, wrapped with `fileport_makeport`.
7. If this process has a link already, close that one first.
8. When the launcher exits, close the link and follow the [end of a lease](#end-of-a-lease).
9. Run the checks off the main thread. They read whole files.

The message has a version, a kind and a reply port. Kind 1 asks for a link. Kind 2 is for `--diagnostics` in a development build and is answered with data only, never with a connection. It is accepted only from a process that runs the manager's own code. In any other build the command line never sends it and the manager refuses it as well, so the rule doesn't rest on the program that asks.

`fileport_makeport` appears to have no public documentation, but the public SDK header has it from macOS 10.7. A test with two processes passed on macOS 15.8.3, 26.7.3 and 27.0.1. The socket works both ways after the sender closes its copy, more descriptors can follow over it, and an answer that nobody reads leaves nothing open. `LOCAL_PEERTOKEN` on a passed socket names the process that last used the other end, so read the engine's token after its first answer.

### Private link

Every message from the launcher is 16 bytes. A file or a text follows the rules below.

| Offset | Size | Field | Values |
| --- | --- | --- | --- |
| 0 | 1 | Version | 2 |
| 1 | 1 | Kind | See below |
| 2 | 2 | Deadline | When the launcher stops waiting, in hundredths of a second on the clock that doesn't run while the Mac sleeps. Only the low 16 bits. 0 if it doesn't say. The manager never works longer on a request than its usual limit. Only a file has none |
| 4 | 4 | Length | Bytes of text after this message, for kind 7 only. Otherwise 0 |
| 8 | 8 | ID | Chosen by the launcher, never 0 and never repeated on one link |

| Kind | The launcher asks for | The manager |
| --- | --- | --- |
| 1 | The free panels | Checks over its own connection that Android lists the app, and answers with the occupied panels |
| 2 | Its panel | Finds the lease that this process holds, gives it the next lease number, and fixes both for the life of the link |
| 3 | A control connection | Passes one with the window role and the fixed panel |
| 4 | A guest connection | The same, for one request |
| 5 | To open or reopen its app | Launches it on the panel |
| 6 | To import a file | Takes one read-only descriptor and imports the file |
| 7 | To deliver a drop | Offers the files imported since the last kind 7 or 8, or the text that follows |
| 8 | To cancel a drop | Stops the import and forgets the files of this drop |
| 9 | Nothing. It says that it has the connection that came with the answer to this ID | Closes its own copy. It sends no answer |

The answer is 16 bytes in the engine's answer format, with the connected descriptor attached for kinds 3 and 4. For kind 1 the two bytes after the result are a mask of the occupied panels, bit 1 for panel 1. Answers can come in another order than the requests, so match the ID.

**Never close a socket that is still in transit.** The manager keeps its copy of a passed connection until kind 9 arrives or the link ends. macOS destroys a socket in transit if its sender has closed it. `unp_gc` in XNU's `bsd/kern/uipc_usrreq.c` runs whenever a local socket on the Mac is freed, by any program. It looks only at files in transit and never at the socket that waits to receive them. A file that nobody has open any more counts as abandoned, and `sorflush` then empties it and ends reading. The launcher gets a valid descriptor that is dead, and the other end can still write without an error. On a Mac with macOS 27.0.1, 7,798 of about 113,000 sockets arrived dead that way, and none of 110,900 when the sender kept its copy. Linux doesn't do this.

- The same holds for the engine's channel, where the engine's answer is the sign.
- Only sockets are harmed. A regular file or shared memory in transit is found by the same search, but nothing is flushed, and it arrives intact.
- A port made with `fileport_makeport` holds the file open by itself, so the Mach service may close its copy at once.
- A launcher that never sends kind 9 keeps its connections counted among its 64 waiting requests, so it runs out of requests itself. There is no time limit. The manager holds up to 64 descriptors for it until its link ends.
- Apart from a fault of ours, a launcher can be connected and not send kind 9 in two cases. A window that hangs is not one of them, because kind 9 goes out from the link's own queue, also for an answer that nobody waits for any more.
  - Its process is stopped, by a debugger or a stop signal. It can't ask for more either, so the manager holds only what it had already asked for, 13 at most. That ends when the process continues or is force quit.
  - Android content has taken it over and it stays silent on purpose. It can reach 64. That ends when its process ends, when Android stops or when the manager closes the link, which request 129 also causes.
- All this is counted for each link, so a launcher process has only one. When it asks for a second, the manager closes the first with everything that it held. Otherwise a launcher that was taken over could open link after link with 64 connections each, and about 160 links would use up the 10,240 files that the manager may open at most. The order in which the requests arrive decides, not the order in which the checks finish. So a request that a launcher gave up on can't close its newer link. A correct launcher closes its link before it asks again.
- With one link each, 15 such launchers normally leave the manager enough open files, because the app raises its own limit when it starts (`OpenFileLimit`). If macOS refuses the raise or the hard limit is low, two of them can use up what the shared folder leaves. New connections then fail for every window until one of the two is quit. We accept that, because it takes two launchers that were taken over and a Mac with a low limit.
- Kind 9 for a connection that nobody sent, or a second time, ends the link.

| Result | Meaning |
| --- | --- |
| 0 to 5 | As from the engine |
| 16 | Android is not ready |
| 17 | Android is locked |
| 18 | Android no longer lists the app |
| 19 | The app can't open this content |
| 20 | The launcher holds no panel, or more than one |
| 21 | Android refused or failed |
| 22 | The launcher has 64 requests waiting |
| 23 | The last window of this panel hasn't settled |
| 24 | The engine doesn't answer |
| 25 | The launcher and the manager speak different versions of this link |

From version 2 on, every version keeps the places of the version, the result, the length and the ID. The manager answers a request of another version with result 25 and doesn't carry it out. A launcher treats an answer of another version the same way. So when a version 3 meets a version 2, the person reads: "This app and Emulatte are different versions. Quit this app and open it again. If that doesn’t help, quit Emulatte and open it again too." Version 1 had no deadline and none of this. A launcher or manager of version 1 only loses the link. It never shipped, so nothing handles it. The engine's channel is a format of its own and stays at 1.

- **The launcher never names a panel, an app or a role.** The manager reads the package and activity from the bundle it verified. It finds the panel by looking at the leases ([SessionRecord.swift](../../Shared/PlayerCore/SessionRecord.swift)): the one that is locked and names this session and this process.
- Kinds 3 to 8 need a fixed panel. The manager checks the lease again for each.
- Every record for a link carries the number that kind 2 fixed. Never look up the panel's current number when passing a connection. A late request would then get the next window's lease.
- The client sends `CONNECT`, waits for `OK`, and only then sends its request. On port 5702 the guest's five seconds have begun by then.
- The guest answers one request on each connection. A launcher asks for a fresh connection for every request and never keeps one for later.
- To launch, the manager first resolves the panel to Android's current display ID over its own connection. A refusal because Android is locked is result 17, so the launcher can ask for the unlock as today.

#### Drops

A launcher opens each dropped file itself, read-only and without following a link, and passes the descriptor. It passes no path and no name.

- The manager checks with `fstat` that the descriptor is a regular file. It takes the name from `F_GETPATH` and refuses the file if that fails. The checks for links, aliases and packages stay in the launcher, because they need the original path.
- It imports over its own connection and keeps the name that Android's reply gives. Kind 7 offers exactly those names, to the package of the verified bundle on the fixed panel.
- A text is at most the guest's request limit. The manager refuses a longer one and closes the link, because it can't skip what it won't read.
- Files that arrived stay in Android Downloads if the offer then fails, as today.
- Promised files are refused, also as today.

A path would be enough while the app is not sandboxed. A descriptor is as easy here, because the link already passes them. It names one file that can't be swapped after the drop. The manager takes the name and a photo's date from it. It tells a photo by the name, or by the Finder's type code if the name has no ending, because asking macOS would go through a folder that perhaps only the launcher may read. It is opened with the launcher's own access, so the manager never opens a file because a window asked. Nothing in this step changes if the app is sandboxed later. A path would then stop working without a security-scoped bookmark.

#### End of a lease

A lease ends when the launcher closes its window, quits or crashes. The kernel frees the lock at once when a process ends, so another launcher can take the same number before anything is closed. The manager therefore does this in order:

1. Refuse kinds 3 to 8 on the old link and stop its import.
2. Send the record that ends the window, with the lease number of the link, and wait for the answer. That closes typing, the display watch, accessibility and every other connection of that panel.
3. Unplug the panel if the launcher didn't.
4. Only then answer kind 2 for that number on another link. Until then that launcher waits.

A panel changes hands only when nothing of its last window can still arrive. The manager waits for the answers to three things, without a time limit: the record that ends the lease, the commands that release the touches and unplug the panel, and any launch or drop that Android may already have. A command that was sent can't be called back, so giving up on it would let it hit the next window. The engine orders its records, but not a record against a command on another connection.

The manager times its commands to the engine on the control connection and on the channel. On both, the engine finishes one before it reads the next, so only the oldest without an answer can be late. Its time starts when it has been written and everything before it has an answer. The engine counts as not answering exactly while such a command is older than 10 seconds. Otherwise fifteen windows that close together could look like a stall.

A command that the Mac hasn't written yet is not the engine's time. The first command without an answer has 60 seconds to be written, because nothing reaches Android before that. After that the warning appears. This doesn't limit how long a command can wait in line: the time of the next one starts only when the one before it has its answer.

All unplugs share one connection, so more of them would only queue behind one that stalls, and handing out other panels would use those up too. While the engine doesn't answer, no window gets a panel, and a new one is refused at once with result 24. Open windows go on. The library names the oldest overdue operation and shows its button to Android Runtime:

| Operation | Sentence |
| --- | --- |
| Pause | "Android hasn’t finished pausing. Wait a moment. If it still doesn’t respond, restart Android." |
| Resume | "Android hasn’t resumed. Wait a moment. If it still doesn’t respond, restart Android." |
| Microphone | "Android hasn’t confirmed the microphone change. If it still doesn’t respond, restart Android." |
| Anything else, and every refused window | "Android isn’t responding. Wait a moment or restart Android to open more windows." |

All that ends by itself with the answer, or when Android stops. The manager doesn't open more connections to get around an engine that doesn't answer.

A launch or drop that waits for Android doesn't count for this. Its panel is listed as occupied until then, so the next launcher takes another one.

The manager refuses a request 2 seconds before its launcher stops waiting, so that the person gets a reason and not only silence. The time counts from the arrival of the request and covers everything the manager does with it. A launcher can make that time shorter than usual but not longer. A request that arrives with no time left is refused and never started. Only the end of a drop still counts then, because its files would otherwise go with the next drop.

The deadline has 16 bits, so it comes round every 655.36 seconds, and it is read correctly only within 327.67 seconds either way. No request may have a limit of 327 seconds or more. The longest is 130, and a test checks them all. The other direction has a gap that we accept: a request that the manager first reads more than 327 seconds after its deadline looks fresh again and gets its usual time, although nobody waits for it. For that the manager would have to hang for over five minutes, awake, with the link still open.

Lookups and imports of a closed window are cancelled. After Android has named the display, the manager checks that the lease is still the same one before it acts. A launch or drop that has gone out is not cancelled, because closing the connection would only hide its answer.

One case is left. Android answers such a request within 60 seconds or the manager closes the connection. Android may still carry it out after that. It names the display of the old window, which has been unplugged by then. That is acceptable as long as Android doesn't give the same number to a new display. The lab has to check that. The manager can't.

Other waits have no limit on purpose either. The first connection of a start waits until the engine has set up Android. A file takes as long as it is large. A display watch and a text session last as long as their window. The end of the link ends all of them.

#### An image without the window port

The manager reads the features of `image.info` over its own connection on port 5701. If they don't include `window-port`, it asks the engine for guest connections with the manager role for its windows, and shows the missing isolation in diagnostics. Launches and drops go through the manager either way.

The missing word is the only reason. If the word is there, a connection to port 5702 that fails is an error, whatever the cause.

### Launcher

1. Look up the name from the session record, send the request and wait for the answer. Then ask for the free panels, take a lease, and only after that ask for connections.
2. Check the audit token of the answer against `PlayerManager` in its own `Info.plist`. Refuse anything else.
3. Trust descriptors because they came over that link. The parent check in `EnginePeer` would see the manager, which made the pair.
4. Read the engine's token for surface handoffs after the engine's first reply. [LineSocket.swift](../../Runtime/Engine/LineSocket.swift) reads it at connect, when it would name the manager. The update confirmation compares these tokens too.

Never use a ticket that a launcher presents on a named socket. A program in the middle could pass it on.

### Our own programs started by somebody else

A signature says whose code runs, not who started it. Any program of the same user can start the app, a launcher or the engine with arguments and environment variables of its choice, and the process still passes every check here. So a check of the code is enough only if that code does nothing for whoever started it.

- **Arguments choose between things that any program may ask for.** `--wake` and `--second-copy` only change how the app opens. A launcher's `--session` can only make it quit, because its app comes from its bundle and its session from the manager. An argument must never return data from the engine or Android, name another engine or file to trust, or answer a question that is meant for the person.
- **Environment variables count as the starter's words.** Outside development the app ignores the ones that choose another image source, and passes the engine only what `RuntimeChecks.inheritedEnvironment` lets through. The hardened runtime makes macOS ignore `DYLD_` variables.
- **Saved settings are no safer than either.** macOS reads an argument such as `-key value` as a setting that comes before the saved one, and the environment can name another home folder. That gives a program nothing new, because it can also edit the files. So outside development a saved setting never counts as the person's consent, for example to share the camera or the location.
- **Development builds are not protected against this.** They accept `--probe`, `--inspect`, kind 2 and the test variables.
- **What remains:** a program can open one of our launchers, which starts Android and shows the app as a click in the Dock would. It gets no connection and no data from that.

Whoever adds an argument or a variable has to check it against this list.

### Rest of the Mac app

1. Add one type that returns a connected descriptor, with one form for the manager and one for a launcher. Use it in `LineSocket`, `GuestSocket` and `CameraSocket` in place of paths.
2. Make the pair before the engine starts, pass one end as standard input and mark the other close-on-exec.
3. Refuse `--probe` and `--inspect` outside development builds. `--diagnostics` collects only files there. In a development build it sends kind 2, and collects only files if the app is not running or does not answer.
4. Sign with the hardened runtime in [build-macos.sh](../../Tools/build-macos.sh). Without it a `DYLD_` variable can load code into the manager. The debug variant leaves it out, allows a debugger and says so in the Runtime page. Its launchers are its own, because they name the exact build that made them.
5. When Android closes a display watch, ask for a new connection at once. Today the window waits 2 seconds, which would show after a resize that gives the panel a new Android ID.
6. Attaching to a running engine stays a development feature for `avo-vmm-dev` and the lab starter.

## Guest service

The Mac side closes the hole without a guest change. The split limits what a launcher can do if Android content takes it over.

1. Listen on vsock port 5702 as well as 5701, with the same check that the peer is the host.
2. On port 5702 read one byte before the request. 1 to 15 is the panel that every later check uses. Refuse any other value and a connection that ends first. Allow 5 seconds in total for this byte and the first request.
3. Keep the port and panel with the connection. Refuse an operation that the port does not allow with an error and no `code`, before reading its arguments.
4. Resolve the panel to Android's display ID once for each connection, and keep that ID. Close the connection when that display goes, also if a new one comes up on the same panel. This includes `displays.watch`, which must end and not fall silent.
5. List `window-port` in the features of `image.info` on port 5701.
6. Record which operations each port allows in [protocol.json](../../Android/GuestService/protocol.json), so both sides test the same list.

| Port 5702 allows | Used for |
| --- | --- |
| `displays`, `displays.watch`, `display.density` | Following and sizing the window's own panel |
| `text.attach` | Typing |
| `clipboard.get`, `clipboard.set` | The Edit menu's copy commands |
| `a11y.watch`, `a11y.action` | VoiceOver, with the grant that the manager made |

Everything else is refused there, including `list`, `launch`, `content.offer`, `file.import`, `a11y.status`, `a11y.connect`, `install`, `shutdown`, notifications, settings, folders, `clipboard.watch` and the virtual device operations. Port 5701 keeps every operation.

**Why a window can't launch.** A review of the first guest version proved that a connection for panel 1 could start Settings and an unrelated app there. Android also moves an app that is open on another display to the display in the request. One window could pull another window's app over, see it and type into it.

**Why the guest keeps the display ID.** The same review removed a panel and put a new one on the same number. The old typing connection stayed open, and Android accepted its text for the new panel. The guest and the Mac each close such connections, so that neither depends on the other.

**The clipboard is not isolated.** It belongs to all of Android. Any window can read and replace it, whichever app copied. The same goes for Downloads, which windows can no longer reach.

## New limits

| Limit | Value | Where | Why | What a person sees |
| --- | --- | --- | --- | --- |
| Time for the panel byte and the first request on port 5702 | 5 seconds in total | Guest | A connection that says nothing must not hold a thread | Nothing. The Mac writes both at once |
| Requests of one launcher waiting at the manager | 64 | Manager | One that misbehaves must not use up the manager's memory. A launcher has 13 at most when everything happens at once. Answers that it hasn't read yet count too, and connections until it says that it has them. The manager refuses requests 65 to 128, and request 129 closes the link | An error that says to wait, or to quit the app and open it again. After a closed link the window closes |
| Links of one launcher process | 1. No limit before | Manager | What a launcher can make the manager hold is limited for each link | Nothing. A correct launcher closes its link before it asks for another. One that doesn't loses the older link |
| The engine takes a window's connection | 10 seconds | Manager | A stalled engine must not hold a launcher's request | "Android isn't ready. Wait a moment and try again." |
| A launcher waits for a connection | 20 seconds | Launcher | The manager gives up 2 seconds sooner, whatever its own steps took, so that its reason arrives | "Android isn't ready. Wait a moment and try again." |
| The engine answers a command from the manager | 10 seconds for each, from when it can begin | Manager | Each takes moments, also under load. An engine that needs longer would use up all panels | The sentence for that operation, see above. It goes away when the engine answers |
| Writing the first command without an answer to the engine | 60 seconds. A warning, not a bound on the time in line | Manager | Nothing reaches Android until then. It is the same time as for a channel that nobody reads | The same |
| A window waits for a panel whose last window hasn't settled | 10 seconds | Manager | That takes moments, or never ends if the engine stalls | "The last window on this Android display hasn't closed yet. Quit this app and open it again." It then gets another panel |
| A launcher waits for its panel | 20 seconds | Launcher | Longer than the manager's own wait | "Emulatte didn't answer in time" |
| Asking Android what its image can do | 5 seconds | Manager | A start must not wait longer for it. A window's first connection asks again | Nothing at a start. Later "Android isn't ready. Wait a moment and try again." |
| Connections that the engine hasn't answered for | 128, of which launchers cause 96 at most | Manager | Each holds an open file, so this bounds what a stalled engine can make the manager hold. The 32 that launchers can't use are room for the manager's own. What counts is who a connection is for, not its role, so a window on an older image and what the manager looks up for launchers count too | "Too many connections to Android are open. Close an app window and try again." |
| A launcher waits for a launch, a delivery or the free panels | 130 seconds | Launcher | Two requests to Android, which may take 60 seconds each | The same |
| A link that nobody reads | 10 seconds without one byte leaving | Both ends | Nobody may keep the writer busy | The app's window closes |
| The engine's channel that nobody reads | 60 seconds without one byte leaving | Manager | Same. It is long because closing the channel stops Android | Android stops |
| The handshake with the manager | 30 seconds, 10 for `--diagnostics` | Launcher, command | The manager reads the launcher's files first | "Emulatte didn't answer in time" |
| The diagnostics report | 10 seconds to send and to read | Both ends | A command must end | The ZIP says "reply took too long" |
| Offering a drop to an app | 60 seconds. None before | Manager, or the launcher with today's engine | As for other requests to Android | An error for that drop |
| Open guest connections for each window | 32 | Engine | A window that is taken over must not use up the guest's threads. A window normally holds three long ones | An error for that request. The window stays |
| Open passed connections in all | The smaller of an eighth of the engine's file limit and a quarter of the Mac's thread limit | Engine | Android's disks and network need files too | An error for that request. It must allow 15 windows, so the engine first raises its own file limit. It starts with the limit that the app raised for itself, or with the old one if macOS refused. The engine logs the result |
| One command line from a window | 64 KiB | Engine | A window must not fill the engine's memory | The connection closes and the window reconnects |
| The `CONNECT` line | 256 bytes within 10 seconds | Engine | Same | An error for that request |

## What changes with today's engine

An engine that doesn't list `passed-connections` keeps its named sockets, and the app connects to those as before. There is no channel, no Mach service and no warning about overdue operations. These two things are different all the same:

- Offering a drop to an app has a limit of 60 seconds. Before, the app waited for Android without an end. A person sees an error for that drop.
- Connections to the engine and to Android open through new code. On macOS a connect by name never waits for the engine. It succeeds at once or fails, so there is nothing to cancel.

## Tests and tools

- **Lab with a real guest.** Add a starter under `Tests/Acceptance`. It starts the engine, holds the channel and opens private named sockets, which it serves with manager connections. The runner, the probes and the checks keep their `--runtime` argument. The engine needs no switch for it, because the starter is its parent.
- **Hosted window tests.** The Python engine reads the same channel. It also opens named sockets of its own for the driver. That code never ships.
- **Unit tests.** Pass socket pairs directly.
- **Release check.** [verify.sh](../../Tools/Release/verify.sh) fails if `avo-vmm` lacks `passed-connections`.

### Cases to cover

1. A separate program of the same user finds no socket in the runtime folder and gets nothing from the Mach service.
2. A program sends the Mach request and then runs `exec` on a genuine launcher. The manager refuses it.
3. The manager refuses a launcher with one changed byte, an extra entitlement or a wrong location.
4. The engine refuses a window record with display 0, 16 or 255. A window connection is refused another display, `pause`, `microphone`, `update-confirm` and plain `subscribe`. It may use `stats` and `subscribe none`.
5. A window connection that writes `CONNECT 5701` reaches only port 5702 on an image with `window-port`. The first byte the guest reads is the manager's, whatever the client sends. A failure there never leads to port 5701.
6. Killing the manager closes every launcher connection, and Android still shuts down cleanly.
7. Bad records, split records, missing or extra descriptors and a full queue leak no descriptor and do not hold up other windows.
8. Surfaces work over passed descriptors, also after a launcher restarts.
9. The launcher refuses an answer from a process that is not its manager.
10. The engine's child processes and `codesign` do not inherit the channel or a passed descriptor.
11. A record that the manager was still preparing when its lease ended gets result 5. A launcher is killed and another takes the same panel at once. The new one gets no connection until the engine has ended the old ones. Text sent on the old typing connection reaches no app.
12. A launcher can't open another app or activity, launch on another panel, or offer a file that the manager did not import in this drop.
13. A drop of a FIFO, a folder, a deleted file and a file that changes during the import fails cleanly. Cancelling leaves the window usable.
14. The 33rd guest connection of a window is refused, and the next window still gets one.
15. An image without `window-port` works, and diagnostics say what is missing.

## Order of work

The engine can start with the channel, the roles and the end of a window, and the guest with the second port. Neither waits for the other. The Mac side starts with the `fileport_makeport` proof. The `harden` patch that removes the listeners lands last, together with the Mac side, because an older app can't use that engine.

## Stage 2: with the Developer ID

- Check the manager by team and identifier. `CodeSignature.requirement` in [LauncherTools.swift](../../Runtime/Launchers/LauncherTools.swift) already builds the text.
- Keep checking launchers by exact hash. They have no team.
- Add a [parent launch constraint](https://developer.apple.com/documentation/security/defining-launch-environment-and-library-constraints) to the release engine, so that only the signed app can start it. Test it on every supported macOS version. The lab starter then needs an ad hoc engine.
- Confirm that the release manager and engine have the hardened runtime, library validation and no `get-task-allow`.
- Consider XPC with a `launchd` service in place of the deprecated `bootstrap_register`.

## Risks

- **Frame memory stays readable.** Ring names follow a pattern with the engine's process ID, so a program of the same user can probably open them. This design protects input and guest operations, not pixels. The separate task covers it.
- **Another program can start the engine.** While the app is closed, it can run a genuine engine on the person's instance and own the channel. Stage 2 covers our signed engine. Nothing here protects the disk files.
- **The clipboard** can carry text between any two windows, as described above.
- **Code injected into our own process** has all its rights. The hardened runtime is the defence.
- **`Process` and inherited descriptors.** Only the three standard ones should reach the engine. Case 10 has to prove it.
- **Development builds stay weaker.** Anyone can make an ad hoc signature, and a program that the person can write can be replaced before it starts.
- **System permissions.** A program with the Accessibility permission can still drive our windows.
