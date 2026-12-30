package org.local.emulatte.guest;

import android.content.Context;
import android.os.PowerManager;
import android.util.JsonWriter;

import org.json.JSONException;
import org.json.JSONObject;
import org.json.JSONTokener;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;

/** Reads one request and runs its operation. */
final class RequestHandler {
    static final int VERSION = 1;

    private final Context mContext;
    private final Displays mDisplays;
    private final Apps mApps;
    private final Installer mInstaller;
    private final PowerManager mPower;
    private final TextClipboard mClipboard;
    private final ContentOffer mContentOffer;
    private final Clock mClock;
    private final HostState mHostState;
    private final SettingsPages mSettingsPages;
    private final LocationSwitch mLocation;

    RequestHandler(Context context) {
        mContext = context;
        mDisplays = new Displays(context);
        mApps = new Apps(context);
        mInstaller = new Installer(context);
        mPower = context.getSystemService(PowerManager.class);
        mClipboard = new TextClipboard(context);
        mContentOffer = new ContentOffer(context);
        mClock = new Clock(context);
        mHostState = new HostState(context);
        mSettingsPages = new SettingsPages(context, mDisplays);
        mLocation = new LocationSwitch(context);
    }

    Displays displays(GuestAccess access) throws RequestException {
        return mDisplays.forAccess(access);
    }

    void monitor(Displays displays, Runnable disconnect) throws RequestException {
        displays.monitor(mContext.getMainExecutor(), disconnect);
    }

    /** Returns true when a streaming operation has already sent its own replies. */
    boolean handle(GuestAccess access, Displays displays, String frame, FileInputStream in,
            OutputStream out, JSONObject reply, long order)
            throws RequestException, IOException, JSONException {
        JSONObject request = parse(frame);
        if (requireInteger(request, "v") != VERSION) {
            throw new RequestException("unsupported protocol version");
        }
        String op = requireString(request, "op");
        if (!displays.active()) {
            throw GuestAccess.denied();
        }
        access.authorize(op, name -> requireInteger(request, name), displays::enabledPort);
        switch (op) {
            case "list" -> mApps.list(reply);
            case "image.info" -> reply.put("image", ImageInfo.read());
            case "displays" -> displays.list(reply);
            case "displays.watch" -> {
                DisplayWatch.stream(mContext, displays, in, out);
                return true;
            }
            case "display.density" -> DisplayDensity.set(mContext, displays,
                    requireInteger(request, "display"), requireInteger(request, "port"),
                    requireInteger(request, "density"));
            case "launch" -> mApps.launch(displays,
                    requireString(request, "package"),
                    requireString(request, "activity"),
                    requireInteger(request, "display"));
            case "icon" -> mApps.icon(
                    requireString(request, "package"), request.opt("size"), reply);
            case "install" -> mInstaller.install(request, in, out);
            case "uninstall" -> Uninstaller.uninstall(
                    mContext, requireString(request, "package"), in.getFD());
            case "app.info", "obb.list" -> {
                sendDetails(op, request, out);
                return true;
            }
            case "app.stop" -> AppControl.stop(mContext, requireString(request, "package"));
            case "app.settings" -> mSettingsPages.openApp(
                    requireString(request, "package"), requireInteger(request, "display"),
                    request.opt("page"));
            case "app.clear.request" -> mSettingsPages.openStorage(
                    requireString(request, "package"), requireInteger(request, "display"));
            case "settings.open" -> mSettingsPages.openPage(
                    requireString(request, "page"), requireInteger(request, "display"));
            case "location.set" -> mLocation.set(request.opt("enabled"));
            case "obb.import" -> Obb.receive(mContext, request, in);
            case "obb.remove" -> Obb.remove(mContext, request);
            case "clipboard.get" -> reply.put("text", mClipboard.read());
            case "clipboard.set" -> mClipboard.write(
                    requireString(request, "text"), in.getFD(), order);
            case "clipboard.watch" -> {
                ClipboardWatch.watch(mContext, in);
                return true;
            }
            case "content.offer" -> mContentOffer.offer(displays, request);
            case "clock.set" -> mClock.set(request);
            case "host.state" -> mHostState.apply(request, reply);
            case "file.import" -> reply.put("name", DownloadImport.receive(mContext, request, in));
            case "diagnostics.log" -> {
                DiagnosticLog.send(mContext, in);
                return true;
            }
            case "file.export" -> {
                FileExport.send(mContext, in, out);
                return true;
            }
            case "folder.attach" -> {
                MacFolderSession.attach(mContext, request, in, out);
                return true;
            }
            case "notifications.status" -> reply.put("allowed", PublicNotifications.access(mContext, false));
            case "notifications.request" -> reply.put("allowed", PublicNotifications.access(mContext, true));
            case "notifications.watch" -> {
                PublicNotifications.watch(mContext, in, out);
                return true;
            }
            case "notifications.open" -> PublicNotifications.open(mContext, mApps, mDisplays,
                    NotificationMirror.token(request.opt("id")), requireString(request, "package"),
                    requireString(request, "activity"), requireInteger(request, "display"));
            case "notifications.dismiss" -> PublicNotifications.dismiss(
                    mContext, NotificationMirror.token(request.opt("id")));
            // Text input: one Mac window types through the input method. See TextInputSession.
            case "text.attach" -> {
                TextInputSession.attach(mContext, displays, request, in, out);
                return true;
            }
            case "a11y.status" -> A11ySession.status(mContext, reply);
            case "a11y.connect" -> {
                A11ySession.open(mContext, requireString(request, "revision"),
                        requireString(request, "grant"), in, out);
                return true;
            }
            case "a11y.watch" -> {
                A11yWatch.stream(mContext, displays, request, in, out);
                return true;
            }
            case "a11y.action" -> A11yActor.act(mContext, displays, request);
            // Return as soon as Android accepts the request. The Mac observes VMM exit.
            case "shutdown" -> mPower.shutdown(false);
            default -> throw new RequestException("unknown operation");
        }
        return false;
    }

    private void sendDetails(String op, JSONObject request, OutputStream out)
            throws RequestException, IOException {
        Wire.ReplyBuffer frame = new Wire.ReplyBuffer();
        Wire.AccessCheck checkExpansion = null;
        try (JsonWriter json = new JsonWriter(new OutputStreamWriter(frame, StandardCharsets.UTF_8))) {
            json.beginObject().name("v").value(VERSION).name("ok").value(true);
            if (op.equals("app.info")) {
                AppDetails.info(mContext, mApps, requireString(request, "package"), json);
            } else {
                checkExpansion = Obb.list(mContext, request, json);
            }
            json.endObject();
        } catch (Wire.ReplyTooLarge e) {
            throw new RequestException("The reply exceeds the Mac's 16 MiB frame limit.");
        }
        if (checkExpansion != null) {
            checkExpansion.check();
        }
        frame.send(out);
    }

    private static JSONObject parse(String text) throws RequestException {
        try {
            JSONTokener tokener = new JSONTokener(text);
            if (tokener.nextValue() instanceof JSONObject request && tokener.nextClean() == 0) {
                return request;
            }
        } catch (JSONException e) {
            // JSONTokener errors can include the entire request, including clipboard text.
            throw new RequestException("request is not valid JSON");
        }
        throw new RequestException("request must be a single JSON object");
    }

    static String requireString(JSONObject object, String name) throws RequestException {
        if (object.opt(name) instanceof String value && !value.isEmpty()) {
            return value;
        }
        throw new RequestException(name + " must be a non-empty string");
    }

    static long requireInteger(JSONObject object, String name) throws RequestException {
        Object value = object.opt(name);
        if (value instanceof Integer || value instanceof Long) {
            return ((Number) value).longValue();
        }
        throw new RequestException(name + " must be an integer");
    }
}
