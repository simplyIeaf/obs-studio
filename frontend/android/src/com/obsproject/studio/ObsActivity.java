package com.obsproject.studio;

import android.Manifest;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.graphics.Insets;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.WindowInsets;
import android.view.WindowManager;

import org.qtproject.qt.android.bindings.QtActivity;

import java.io.File;
import java.lang.reflect.Field;
import java.util.LinkedHashSet;
import java.util.Locale;
import java.util.Set;

public class ObsActivity extends QtActivity {
    private static final String TAG = "obs";
    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final float DESKTOP_WIDTH = 1100.0f;
    private static final float DESKTOP_HEIGHT = 620.0f;
    private static final int REQUEST_CAMERA = 101;
    private static final int REQUEST_MICROPHONE = 102;
    private static final int IME_FLAGS = 0x10000000 | 0x02000000;
    private static final long SPLASH_TIMEOUT_MS = 120000;
    private static ObsActivity instance;
    private static final Set<String> pendingPermissions = new LinkedHashSet<>();
    private static boolean resumed;
    private View splash;
    private boolean splashRemoved;

    static void runOnUi(Runnable task) {
        handler.post(task);
    }

    @Override
    public void onCreate(Bundle savedInstanceState) {
        instance = this;
        ObsCapture.init(getApplicationContext());
        DataSetup.prepare(getApplicationContext());
        prepareEnvironment();
        System.loadLibrary("android-capture");
        super.onCreate(savedInstanceState);
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_PAN);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        enableSustainedPerformance();
        showSplash();
        installImeFix();
        installInsetsPadding();
    }

    private void installInsetsPadding() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return;
        }
        final View content = findViewById(android.R.id.content);
        if (content == null) {
            return;
        }
        content.setOnApplyWindowInsetsListener((view, insets) -> {
            Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            return insets;
        });
        content.requestApplyInsets();
    }

    private void enableSustainedPerformance() {
        try {
            PowerManager power = (PowerManager) getSystemService(POWER_SERVICE);
            if (power != null && power.isSustainedPerformanceModeSupported()) {
                getWindow().setSustainedPerformanceMode(true);
            }
        } catch (RuntimeException error) {
            Log.w(TAG, "Sustained performance mode is unavailable", error);
        }
    }

    private void prepareEnvironment() {
        File data = DataSetup.dataDirectory(this);
        File videos = DataSetup.videoDirectory(this);

        DisplayMetrics metrics = new DisplayMetrics();
        getWindowManager().getDefaultDisplay().getRealMetrics(metrics);
        float width = Math.max(metrics.widthPixels, metrics.heightPixels) / metrics.density;
        float height = Math.min(metrics.widthPixels, metrics.heightPixels) / metrics.density;
        float scale = Math.min(1.0f, Math.min(width / DESKTOP_WIDTH, height / DESKTOP_HEIGHT));

        try {
            Os.setenv("HOME", data.getAbsolutePath(), true);
            Os.setenv("XDG_CONFIG_HOME", data.getAbsolutePath(), true);
            Os.setenv("OBS_PLUGINS_PATH", DataSetup.pluginCache(this).getAbsolutePath(), true);
            if (videos != null) {
                Os.setenv("OBS_ANDROID_VIDEO_DIR", videos.getAbsolutePath(), true);
            }
            Os.setenv("QT_SCALE_FACTOR", String.format(Locale.US, "%.3f", scale), true);
        } catch (ErrnoException error) {
            Log.e(TAG, "Failed to set the environment", error);
        }
    }

    private void showSplash() {
        splash = StartupActivity.buildSplash(this, null);
        addContentView(splash, new ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT));
        handler.postDelayed(this::removeSplash, SPLASH_TIMEOUT_MS);
    }

    private void removeSplash() {
        if (splashRemoved || splash == null) {
            return;
        }
        splashRemoved = true;
        final View view = splash;
        view.animate().alpha(0f).setDuration(250).withEndAction(() -> {
            ViewGroup parent = (ViewGroup) view.getParent();
            if (parent != null) {
                parent.removeView(view);
            }
        }).start();
        splash = null;
    }

    public static void appReady() {
        runOnUi(() -> {
            if (instance != null) {
                instance.removeSplash();
            }
        });
    }

    private void installImeFix() {
        getWindow().getDecorView().getViewTreeObserver()
                .addOnGlobalFocusChangeListener(new ViewTreeObserver.OnGlobalFocusChangeListener() {
                    @Override
                    public void onGlobalFocusChanged(View oldFocus, View newFocus) {
                        if (newFocus == null || !newFocus.getClass().getSimpleName().equals("QtEditText")) {
                            return;
                        }
                        try {
                            Field field = newFocus.getClass().getDeclaredField("m_imeOptions");
                            field.setAccessible(true);
                            field.setInt(newFocus, field.getInt(newFocus) | IME_FLAGS);
                        } catch (ReflectiveOperationException | RuntimeException error) {
                            Log.d(TAG, "Could not adjust the keyboard options", error);
                        }
                    }
                });
    }

    static ObsActivity current() {
        return instance;
    }

    static boolean hasPermission(String name) {
        return instance != null && instance.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED;
    }

    static void askPermission(final String name, final int code) {
        runOnUi(() -> {
            if (instance == null || instance.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED) {
                ObsCapture.refresh();
                return;
            }
            if (!resumed) {
                pendingPermissions.add(name + ":" + code);
                return;
            }
            instance.requestOrOpenSettings(name, code);
        });
    }

    private void requestOrOpenSettings(String name, int code) {
        boolean asked = getPreferences(MODE_PRIVATE).getBoolean("asked_" + name, false);
        if (asked && !shouldShowRequestPermissionRationale(name)) {
            try {
                startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:" + getPackageName())));
            } catch (RuntimeException error) {
                Log.w(TAG, "Could not open the app settings", error);
            }
            return;
        }
        getPreferences(MODE_PRIVATE).edit().putBoolean("asked_" + name, true).apply();
        requestPermissions(new String[] {name}, code);
    }

    static void askCamera() {
        askPermission(Manifest.permission.CAMERA, REQUEST_CAMERA);
    }

    static void askMicrophone() {
        askPermission(Manifest.permission.RECORD_AUDIO, REQUEST_MICROPHONE);
    }

    @Override
    protected void onResume() {
        super.onResume();
        resumed = true;
        ObsCapture.setPaused(false);

        if (!pendingPermissions.isEmpty()) {
            Set<String> queued = new LinkedHashSet<>(pendingPermissions);
            pendingPermissions.clear();
            for (String entry : queued) {
                int split = entry.lastIndexOf(':');
                askPermission(entry.substring(0, split), Integer.parseInt(entry.substring(split + 1)));
            }
        }
    }

    @Override
    protected void onPause() {
        resumed = false;
        ObsCapture.setPaused(true);
        super.onPause();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        ObsCapture.refresh();
        if (requestCode == REQUEST_CAMERA || requestCode == REQUEST_MICROPHONE) {
            ObsCapture.permissionResult(requestCode == REQUEST_CAMERA);
        }
    }

    @Override
    protected void onDestroy() {
        if (instance == this) {
            instance = null;
        }
        super.onDestroy();
    }
}
