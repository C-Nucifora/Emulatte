package org.local.emulatte.guest;

import android.content.Context;
import android.os.Bundle;
import android.provider.Settings;

import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.OutputStream;

/** Drive the real session from recovery through a live Settings removal and another startup. */
public final class A11yStatusTest {
    private final Context context = new Context();
    private final A11yBridge bridge = new A11yBridge();

    private static void check(boolean value) {
        if (!value) {
            throw new AssertionError();
        }
    }

    private JSONObject status(boolean enabled, boolean revoked) throws Exception {
        JSONObject reply = new JSONObject();
        A11ySession.status(context, reply);
        check(Boolean.valueOf(enabled).equals(reply.opt("enabled")));
        check(Boolean.valueOf(revoked).equals(reply.opt("revoked")));
        return reply;
    }

    private void failedRead(Bundle result) throws Exception {
        context.resolver.reply = result;
        try {
            A11ySession.status(context, new JSONObject());
            throw new AssertionError("Accepted a failed Settings read");
        } catch (RequestException expected) {
            check("unavailable".equals(expected.getCode()));
        }
    }

    private void run() throws Exception {
        A11ySession.recover(context);
        JSONObject idle = status(false, false);
        String revision = (String) idle.opt("revision");
        context.resolver.onEnable = bridge::onServiceConnected;
        // The socket double invokes this on the first blocking poll after ready.
        android.system.Os.onWait = () -> {
            try {
                check(revision.equals(status(true, false).opt("revision")));
                Bundle listed = context.resolver.reply;
                failedRead(null);
                failedRead(new Bundle());
                context.resolver.reply = listed;
                check(revision.equals(status(true, false).opt("revision")));
                check(A11ySession.allows(context, "grant"));
                check(A11ySession.holdsGrant("grant") && !A11ySession.holdsGrant("old"));

                listed.putString(Settings.Secure.VALUE, "other/.Service");
                JSONObject off = status(false, true);
                check(idle.opt("instance").equals(off.opt("instance")));
                check(!revision.equals(off.opt("revision")));
                check(off.opt("revision").equals(context.prefs.getString("revision", null)));
                check(context.prefs.getBoolean("revoked", false));
                check(!A11ySession.allows(context, "grant"));
                check(!A11ySession.holdsGrant("grant"));
            } catch (Exception e) {
                throw new AssertionError(e);
            } finally {
                bridge.onDestroy();
            }
        };
        A11ySession.open(context, revision, "grant", new FileInputStream(new FileDescriptor()),
                OutputStream.nullOutputStream());
        Object rotated = status(false, true).opt("revision");
        A11ySession.recover(context);
        check(rotated.equals(status(false, true).opt("revision")));
    }

    public static void main(String[] args) throws Exception {
        new A11yStatusTest().run();
        System.out.println("pass: live accessibility status, provider failure and persisted revocation");
    }
}
