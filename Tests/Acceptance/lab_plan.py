"""Print the session without opening sockets, creating files or calling adb."""

import shlex

from lab_cases import CASES, PACKAGE, form_cases, launch_command
from lab_pin import LISTENER, broadcast, pin_command, start_worker
from lab_sharing import SERVICE, SERVICES, SWIPE_DEFAULT, SWIPE_POLICY, swipe_command

DISPLAY = "<panel>"
PAGE = ("<browser>", "http://127.0.0.1:<guest-port>/<random-path>")


def preview(args):
    args.adb = args.adb or "<serial>"

    def adb(*command):
        print(shlex.join(["adb", "-s", args.adb, *command]))

    def shell(*command):
        adb("shell", *command)

    def launch(*values, **flags):
        adb(*launch_command(DISPLAY, *values, **flags))

    def trace():
        adb("logcat", "-d", "-v", "raw", "-s", "EmulatteLab:D")

    def inspect(kind, revealed=False, animated=False):
        launch(kind, revealed, animated, page=PAGE)
        print("# Connect and watch. Check first focus and synthetic text exposure.")
        if kind == "compose" and revealed:
            trace()
            trace()
        if not revealed:
            samples("Hidden, focused then unfocused")
            print("# Click Reveal.")
        samples("Revealed, focused then unfocused")
        if kind == "nested":
            print("# Disconnect, reconnect and compare the two-level embedded field.")
            samples("Revealed, focused then unfocused")
        else:
            if kind == "compose" and revealed:
                trace()
                print("# Reconnect with ordinary focus. Sample before refocusing the password.")
                trace()
                trace()
                shell("dumpsys", "input_method")
                samples("Revealed, focused then unfocused")
            print("# Click Hide and sample again.")
            shell("dumpsys", "input_method")
            if kind == "compose" and revealed:
                trace()

    def samples(description):
        print("#", description)
        for _ in range(2):
            shell("dumpsys", "input_method")

    def lock():
        print("# If listener access is absent, grant it temporarily.")
        shell("cmd", "notification", "allow_listener", LISTENER)
        launch("large")
        shell(*start_worker("<nonce>"))
        print("# Connect the bridge and notification watch. Verify the first public post.")
        shell(*broadcast("<nonce>", "post", 1))
        print("# Attach the synthetic folder. Select lab.bin through display 0 accessibility.")
        shell(*broadcast("<nonce>", "pick"))
        print("# Poll every 100 ms until open.")
        shell(*broadcast("<nonce>", "status"))
        shell(*broadcast("<nonce>", "write"))
        print("# Pause the first write and snapshot. Feed one random PIN on stdin to this shell.")
        print(shlex.join(pin_command(args)))
        shell("input", "keyevent", "KEYCODE_SLEEP")
        print("# Wait for lock. Drain pending frames. Check withdrawals and refused operations.")
        print("# Poll until the write finishes. Retry fresh ranges and poll until blocked.")
        for op in ("status", "retry", "status"):
            shell(*broadcast("<nonce>", op))
        shell(*broadcast("<nonce>", "post", 2))
        print("# Check the streams stay quiet. Close PIN shell stdin to clear, verify and wake.")
        print("# Wait for a new snapshot. Verify a fresh public post.")
        shell(*broadcast("<nonce>", "post", 3))
        print("# Disconnect. Revoke listener access only if granted by this session.")
        shell("cmd", "notification", "disallow_listener", LISTENER)

    selected = CASES if args.case == "all" else (args.case,)
    print("# Offline preview. Angle brackets stand for runtime values.")
    if args.case != "panel-reopen":
        print("# One-time installation from the bundle is separate from cases.")
        print("# Check SHA256SUMS and the source commit. Run displays to check the engine and build.")
        for parts in (("shell", "getprop", "ro.debuggable"), ("shell", "getprop", "ro.build.type"),
                      ("shell", "getprop", "ro.build.fingerprint"), ("shell", "am", "get-current-user"),
                      ("shell", "locksettings", "verify", "--user", "0"),
                      ("install", "-t", "-g", "EmulatteLab.apk"),
                      ("install", "-r", "--allow-persistent", "EmulatteGuestService-lab.apk"),
                      ("reboot",), ("wait-for-device",), ("shell", "getprop", "sys.boot_completed")):
            print("#", shlex.join(["adb", "-s", args.adb, *parts]))
        print("# Repeat the boot check every second until 1. Begin cases.")
    print("# Check private engine sockets, developer features, image type and adb fingerprint.")
    for prop in ("ro.debuggable", "ro.build.type", "ro.build.fingerprint"):
        shell("getprop", prop)
    shell("pm", "path", PACKAGE)
    print("# Refuse revoked accessibility consent.")
    shell("am", "get-current-user")
    if args.case == "panel-reopen":
        print("# Case panel-reopen. Start awake and unlocked. Reuse one free port.")
        print("# Keep one accessibility grant open across both panels.")
        for _ in range(2):
            print("# Create a 720x1280 panel at 60 Hz. Use the guest launcher for the native lab form.")
            print("# Open a fresh watch. Check both fields before moving focus, then focus the")
            print("# password and the ordinary field. Sample after one second and close the watch.")
            shell("pidof", PACKAGE, "||", "true")
            shell("pidof", SERVICE)
            print("# Remove this panel by port and display ID.")
        print("# Close the grant. Require new display IDs, unchanged process IDs and readable ordinary fields.")
        return
    if set(selected) & {"lock", "swipe", "install-locked", "install-lock-pending"}:
        print("# Stop if user 0 already has a credential.")
        shell("locksettings", "verify", "--user", "0")
    shell("input", "keyevent", "KEYCODE_WAKEUP")
    shell("wm", "dismiss-keyguard")
    print("# Create a free 720x1280 panel at 60 Hz. Save the current trace tag.")
    shell("getprop", "log.tag.EmulatteLab")
    shell("setprop", "log.tag.EmulatteLab", "DEBUG")
    for name in selected:
        print("# Case", name)
        if name in ("fields", "revealed", "browser", "nested"):
            print("# Retry only on field or focus changes. Three attempts share one timeout.")
        if name in ("fields", "revealed"):
            trace()
        if name == "fields":
            for kind in ("native", "compose", "web"):
                inspect(kind)
        elif name == "timing":
            launch("native")
            for n in range(50):
                print("# Focus password, then", "button" if n % 2 else "ordinary field", n + 1)
                trace()
                trace()
            print("# Focus ordinary field and count keyboard restarts.")
            trace()
            shell("input", "-d", DISPLAY, "text", "abcdefghij")
            trace()
        elif name == "forms":
            launch("blank")
            for number, kind, signup in form_cases():
                launch(kind, signup=signup, form=number)
                print("# Move focus, count masked ordinary fields after 1 s, reveal, hide and recount.")
        elif name in ("revealed", "browser"):
            if name == "revealed":
                for kind in ("native", "compose", "web"):
                    if kind == "compose":
                        shell("setprop", "log.tag.EmulatteLab", "VERBOSE")
                    for animated in (False, True):
                        inspect(kind, True, animated)
                    if kind == "compose":
                        shell("setprop", "log.tag.EmulatteLab", "DEBUG")
                for reconnect in (False, True):
                    shell("am", "force-stop", PACKAGE)
                    launch("restart")
                    trace()
                    print("# Record sign-in PID, task, root and view. Click Sign in and wait for Reopen.")
                    trace()
                    shell("am", "kill", "--user", "0", PACKAGE)
                    shell("pidof", PACKAGE, "||", "true")
                    if reconnect:
                        print("# Reconnect before Reopen. Check the stale mark on Send.")
                    else:
                        print("# Reopen on the same watch. Check Send is readable.")
                    trace()
                    trace()
                    print("# Click Restored and check the task leaves recent apps.")
                print("# Reset the fixture view counter.")
                shell("am", "force-stop", PACKAGE)
                trace()
                launch("fresh")
                trace()
                print("# Require a new task with the same root and view and readable Send.")
            print("# Serve the packaged HTML on loopback. Skip absent or unready browsers.")
            adb("reverse", "tcp:0", "tcp:<host-port>")
            shell("cmd", "package", "query-activities", "--brief", "--components",
                  "-a", "android.intent.action.VIEW", "-d", PAGE[1])
            inspect("browser")
            for animated in (False, True):
                inspect("browser", True, animated)
            adb("reverse", "--remove", "tcp:<guest-port>")
        elif name == "lists":
            for kind in ("compose-list", "web-list"):
                launch("blank")
                trace()
                launch(kind)
                print("# Check rows 1–5. Click Next rows 199 times through 996–1000. Count new marks.")
                trace()
        elif name == "nested":
            inspect("nested")
        elif name == "lock":
            lock()
        elif name == "tree":
            from lab_tree import LABEL_MODE
            launch("tree")
            print("# Check the heading, pane and container, cut text, field error and label ID,")
            print("# French Compose roles, masked password and both link ranges. Activate terms.")
            print("# Time first snapshots of the same panel on two fresh watches.")
            shell("getprop", LABEL_MODE)
            for mode in ("without", "with"):
                shell("setprop", LABEL_MODE, mode)
                trace()
                print("# Check the label relation and the fresh timing for this mode.")
                trace()
            shell("setprop", LABEL_MODE, "<previous>")
        elif name in ("limits", "mac-commit"):
            from lab_limits import GUEST, SAMPLES, TRACE, WINDOWS
            if name == "limits":
                launch("long-text")
                print("# Find the link Terms in the long text, press it and wait for Opened terms.")
            for count in (1, WINDOWS):
                print(f"# Measure {count} window(s). Create the missing panels.")
                print("# Stream this service's counters between two markers.")
                if args.frame_times:
                    if count > 1:
                        print("# Start this on the other panels.")
                        launch("views", animated=True, layout=args.view_layout)
                    print("# Start the typing panel last with a fresh nonzero 24-bit token.")
                    launch("views", animated=True, layout=args.view_layout, typing_token="<token>")
                    print("# Subscribe to this port on control.sock and verify the empty marker before typing.")
                    print("# Match frame events to the marker and report missing prefixes separately.")
                else:
                    print("# Start this on each panel.")
                    launch("views", animated=True, layout=args.view_layout)
                shell("pidof", GUEST)
                adb(*TRACE)
                shell("log", "-p", "i", "-t", "EmulatteMeasure", "<start>")
                if args.burst:
                    from lab_burst import GAP_MS, LETTERS
                    route = "5702 with each panel's port byte" if args.burst == "window" else "5701"
                    print(f"# Grant accessibility on 5701. Watch and act through {route}.")
                    print("# Click and focus once. Keep one text.attach connection to the first panel.")
                    print(f"# Send {len(LETTERS)} distinct letters {GAP_MS} ms apart while timing applied replies.")
                    print("# Check the final value independently in the same focused field.")
                else:
                    print(f"# Click the button, focus the field again and type a letter {SAMPLES} times in the first window.")
                    if name == "mac-commit":
                        print("# Check the lab editor via text.attach on the first panel's port.")
                        print("# Time each commit until the same focused field changes. Check applied.")
                    else:
                        shell("input", "-d", DISPLAY, "text", "a")
                shell("dumpsys", "meminfo", GUEST)
                shell("log", "-p", "i", "-t", "EmulatteMeasure", "<end>")
                shell("pidof", GUEST)
            print("# Remove the panels.")
        elif name in ("install-locked", "install-lock-pending"):
            from lab_install import INSTALLER, PROBE
            print("# Check the probe and installer are absent before setting the temporary PIN.")
            shell("pm", "list", "packages", "-u", "--user", "0")
            shell("dumpsys", "package", "installs")
            shell("dumpsys", "activity", "activities")
            print(shlex.join(pin_command(args)))
            if name == "install-lock-pending":
                print("# Stream the probe and wait for the guest event, session and display 0 prompt.")
            shell("input", "keyevent", "KEYCODE_SLEEP")
            print("# Wait for lock, wake and check the lock again.")
            shell("input", "keyevent", "KEYCODE_WAKEUP")
            if name == "install-locked":
                print("# Send the install header. Require locked, no session, no prompt and no probe.")
            else:
                print("# Require a quiet connection, pending question and absent probe under lock.")
                print("# Clear the temporary PIN and wait for the original question after unlock.")
                print("# Wait for the keyguard to disappear and the installer to have focus on display 0.")
                shell("dumpsys", "window", "displays")
                shell("input", "keyevent", "KEYCODE_BACK")
                print("# Require aborted and no remaining session, installer or probe.")
            shell("dumpsys", "package", "installs")
            shell("dumpsys", "activity", "activities")
            shell("pm", "list", "packages", "-u", "--user", "0")
            print("# Only if a prompt or a newly installed probe remains, clean it up.")
            shell("am", "force-stop", "--user", "0", INSTALLER)
            shell("pm", "uninstall", PROBE)
            if name == "install-locked":
                print("# Close PIN shell stdin to clear, verify and wake.")
        elif name == "service-off":
            print("# Check the idle switch and require an empty accessibility list.")
            shell("settings", "get", "secure", SERVICES)
            print("# Connect and check Android lists only the active bridge.")
            shell("settings", "get", "secure", SERVICES)
            shell("settings", "delete", "secure", SERVICES)
            print("# Require revocation, a new revision, a disabled watch and a refused stale grant.")
            shell("settings", "get", "secure", SERVICES)
        elif name == "swipe":
            shell(*SWIPE_DEFAULT)
            shell(*SWIPE_POLICY)
            shell("pm", "path", SERVICE)
            launch("blank")
            print("# Connect and poll the helper for a hidden, nonsecure keyguard.")
            adb(*swipe_command("<guest-apk>", "state"))
            adb(*swipe_command("<guest-apk>", "show"))
            print("# Poll until showing. Compare a new watch and an action on a missing node.")
            adb(*swipe_command("<guest-apk>", "state"))
            adb(*swipe_command("<guest-apk>", "state"))
            shell("wm", "dismiss-keyguard")
            print("# If still hidden and both policies disable swipe, report it as unreachable.")
            print("# Poll until hidden. Check the watch resumes if it paused.")
            adb(*swipe_command("<guest-apk>", "state"))
        if name in ("fields", "revealed"):
            trace()
            print("# Count password editor reports with an unknown display.")
    print("# Stop the fixture, restore the trace tag and remove the panel.")
    shell("am", "force-stop", PACKAGE)
    shell("setprop", "log.tag.EmulatteLab", "<previous>")
