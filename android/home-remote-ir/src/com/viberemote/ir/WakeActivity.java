package com.viberemote.ir;

import android.app.Activity;
import android.os.Bundle;

/**
 * Minimal auto-finishing Activity to clear Android stopped-package state after USB install.
 */
public final class WakeActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        finish();
    }
}
