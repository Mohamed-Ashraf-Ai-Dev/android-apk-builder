package com.mohamed.buildertest;

import android.app.Activity;
import android.content.pm.PackageInfo;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;
import android.view.View;

import com.google.gson.Gson;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Proof activity for the no-Gradle build pipeline.
 *
 * It draws what it knows about itself, and it builds that text with Gson, which
 * is not on the Android platform: if the Maven resolver or the dex step were
 * broken, this class would not link, and if the jar were missing at runtime the
 * app would die with NoClassDefFoundError instead of drawing.
 */
public class MainActivity extends Activity {

    private static final String TAG = "BUILDERTEST";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(new ProofView());
        Log.i(TAG, "BUILDERTEST OK " + facts());
    }

    private String facts() {
        Map<String, String> map = new LinkedHashMap<>();
        map.put("built", "without Gradle");
        map.put("package", getPackageName());
        map.put("android", Build.VERSION.RELEASE);
        map.put("sdk", String.valueOf(Build.VERSION.SDK_INT));
        map.put("abi", Build.SUPPORTED_ABIS[0]);
        try {
            PackageInfo info = getPackageManager().getPackageInfo(getPackageName(), 0);
            map.put("version", info.versionName + " (" + info.versionCode + ")");
        } catch (Exception e) {
            map.put("version", "?");
        }
        map.put("gson", new Gson().toJson(map).length() + " bytes of json");
        return new Gson().toJson(map);
    }

    private class ProofView extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final String text = facts();

        ProofView() {
            super(MainActivity.this);
        }

        @Override
        protected void onDraw(Canvas canvas) {
            canvas.drawColor(Color.rgb(12, 14, 20));

            paint.setColor(Color.rgb(38, 200, 160));
            canvas.drawCircle(getWidth() / 2f, getHeight() * 0.28f, Math.min(getWidth(), getHeight()) * 0.13f, paint);

            paint.setColor(Color.WHITE);
            paint.setTextSize(Math.max(28f, getWidth() / 22f));
            paint.setTextAlign(Paint.Align.CENTER);
            canvas.drawText("APK built", getWidth() / 2f, getHeight() * 0.52f, paint);
            canvas.drawText("without Gradle", getWidth() / 2f, getHeight() * 0.52f + paint.getTextSize() * 1.2f, paint);

            paint.setColor(Color.rgb(150, 158, 175));
            paint.setTextSize(Math.max(18f, getWidth() / 42f));
            float y = getHeight() * 0.68f;
            for (String line : text.replace("{", "").replace("}", "").split(",")) {
                canvas.drawText(line.trim(), getWidth() / 2f, y, paint);
                y += paint.getTextSize() * 1.5f;
            }
        }
    }
}
