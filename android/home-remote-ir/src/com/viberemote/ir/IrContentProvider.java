package com.viberemote.ir;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Binder;
import android.os.Bundle;
import android.os.Process;

/**
 * Synchronous ADB ContentProvider bridge for ConsumerIrManager (`adb shell content call`).
 */
public final class IrContentProvider extends ContentProvider {
    @Override
    public boolean onCreate() {
        return true;
    }

    @Override
    public Bundle call(String method, String arg, Bundle extras) {
        int callingUid = Binder.getCallingUid();
        if (callingUid != Process.SHELL_UID && callingUid != Process.ROOT_UID && callingUid != Process.myUid()) {
            throw new SecurityException("unauthorized_caller");
        }
        Bundle out = new Bundle();
        Context ctx = getContext();
        if (ctx == null) {
            out.putString("json", "{\"ok\":false,\"error\":\"no_context\"}");
            return out;
        }
        if ("status".equals(method)) {
            out.putString("json", IrBroadcastReceiver.handleStatus(ctx));
            return out;
        }
        if ("transmit".equals(method)) {
            int freq = (extras != null) ? extras.getInt("freq", 38000) : 38000;
            String csv = (extras != null) ? extras.getString("pattern_csv") : null;
            if ((csv == null || csv.isEmpty()) && arg != null && !arg.isEmpty()) {
                csv = arg;
            }
            out.putString("json", IrBroadcastReceiver.handleTransmit(ctx, freq, null, csv));
            return out;
        }
        out.putString("json", "{\"ok\":false,\"error\":\"unknown_method\"}");
        return out;
    }

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        return null;
    }

    @Override
    public String getType(Uri uri) {
        return null;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] selectionArgs) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) {
        return 0;
    }
}
