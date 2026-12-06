package com.viberemote.ir;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.hardware.ConsumerIrManager;

/**
 * Minimal ADB-triggered bridge around Android ConsumerIrManager for local USB-tethered IR control.
 */
public final class IrBroadcastReceiver extends BroadcastReceiver {
    public static final String ACTION_STATUS = "com.viberemote.ir.STATUS";
    public static final String ACTION_TRANSMIT = "com.viberemote.ir.TRANSMIT";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null) {
            setResult(Activity.RESULT_CANCELED, "{\"ok\":false,\"error\":\"null_intent\"}", null);
            return;
        }
        String action = intent.getAction();
        if (ACTION_STATUS.equals(action)) {
            String json = handleStatus(context);
            int code = json.contains("\"ok\":true") ? Activity.RESULT_OK : Activity.RESULT_CANCELED;
            setResult(code, json, null);
            return;
        }

        if (ACTION_TRANSMIT.equals(action)) {
            int freq = intent.getIntExtra("freq", 38000);
            int[] pattern = intent.getIntArrayExtra("pattern");
            String csv = intent.getStringExtra("pattern_csv");
            String json = handleTransmit(context, freq, pattern, csv);
            int code = json.contains("\"ok\":true") ? Activity.RESULT_OK : Activity.RESULT_CANCELED;
            setResult(code, json, null);
            return;
        }

        setResult(Activity.RESULT_CANCELED, "{\"ok\":false,\"error\":\"unknown_action\"}", null);
    }

    static String handleStatus(Context context) {
        ConsumerIrManager ir = (ConsumerIrManager) context.getSystemService(Context.CONSUMER_IR_SERVICE);
        if (ir == null) {
            return "{\"ok\":false,\"error\":\"no_ir_service\"}";
        }
        boolean hasIr = ir.hasIrEmitter();
        StringBuilder sb = new StringBuilder();
        sb.append("{\"ok\":true,\"has_ir\":").append(hasIr).append(",\"ranges\":[");
        if (hasIr) {
            ConsumerIrManager.CarrierFrequencyRange[] ranges = ir.getCarrierFrequencies();
            if (ranges != null) {
                for (int i = 0; i < ranges.length; i++) {
                    if (i > 0) sb.append(",");
                    sb.append("[").append(ranges[i].getMinFrequency()).append(",")
                      .append(ranges[i].getMaxFrequency()).append("]");
                }
            }
        }
        sb.append("]}");
        return sb.toString();
    }

    static String handleTransmit(Context context, int freq, int[] pattern, String csv) {
        ConsumerIrManager ir = (ConsumerIrManager) context.getSystemService(Context.CONSUMER_IR_SERVICE);
        if (ir == null) {
            return "{\"ok\":false,\"error\":\"no_ir_service\"}";
        }
        if (!ir.hasIrEmitter()) {
            return "{\"ok\":false,\"error\":\"no_ir_emitter\"}";
        }
        if (freq < 20000 || freq > 60000) {
            return "{\"ok\":false,\"error\":\"invalid_freq\"}";
        }
        if ((pattern == null || pattern.length == 0) && csv != null && !csv.isEmpty()) {
            pattern = parseCsv(csv);
        }
        if (pattern == null || pattern.length < 2 || (pattern.length % 2) != 0) {
            return "{\"ok\":false,\"error\":\"invalid_pattern_length\"}";
        }
        for (int v : pattern) {
            if (v <= 0 || v > 500000) {
                return "{\"ok\":false,\"error\":\"invalid_pulse_duration\"}";
            }
        }
        try {
            ir.transmit(freq, pattern);
            return "{\"ok\":true,\"freq\":" + freq + ",\"pulses\":" + pattern.length + "}";
        } catch (Exception exc) {
            String msg = String.valueOf(exc.getMessage()).replace("\"", "'");
            return "{\"ok\":false,\"error\":\"" + msg + "\"}";
        }
    }

    private static int[] parseCsv(String csv) {
        String[] parts = csv.trim().split(",");
        int[] out = new int[parts.length];
        try {
            for (int i = 0; i < parts.length; i++) {
                out[i] = Integer.parseInt(parts[i].trim());
            }
            return out;
        } catch (NumberFormatException exc) {
            return null;
        }
    }
}
