package com.obsproject.studio;

import android.Manifest;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioPlaybackCaptureConfiguration;
import android.media.AudioRecord;
import android.media.projection.MediaProjection;
import android.net.Uri;
import android.os.Handler;
import android.os.PowerManager;
import android.provider.Settings;
import android.os.Looper;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.Display;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;

public final class ObsCapture {
    private static final String TAG = "obs";
    private static final int SAMPLE_RATE = 48000;
    private static final Handler handler = createWorker();

    private static Handler createWorker() {
        android.os.HandlerThread thread = new android.os.HandlerThread("obs-capture");
        thread.start();
        return new Handler(thread.getLooper());
    }

    private static Context context;
    private static MediaProjection projection;
    private static VirtualDisplay virtualDisplay;
    private static AudioThread audioThread;
    private static boolean videoWanted;
    private static boolean audioWanted;
    private static boolean videoActive;
    private static boolean requesting;
    private static boolean denied;
    private static int width;
    private static int height;

    private static native Surface nativeCreateSurface(int width, int height);

    private static native int nativeCaptureLimit();

    static native void nativeBrowserFrame(long id, ByteBuffer buffer, int width, int height);

    private static native void nativePermissionGranted(boolean camera);

    private static native void nativeSetPaused(boolean paused);

    static void setPaused(boolean paused) {
        try {
            nativeSetPaused(paused);
        } catch (UnsatisfiedLinkError error) {
            Log.w(TAG, "Native library is not loaded yet");
        }
    }

    private static native void nativeAudio(ByteBuffer buffer, int frames, int sampleRate);

    static void init(Context applicationContext) {
        if (context != null) {
            return;
        }
        context = applicationContext;

        DisplayManager manager = (DisplayManager) context.getSystemService(Context.DISPLAY_SERVICE);
        manager.registerDisplayListener(new DisplayManager.DisplayListener() {
            @Override
            public void onDisplayAdded(int id) {
            }

            @Override
            public void onDisplayRemoved(int id) {
            }

            @Override
            public void onDisplayChanged(int id) {
                if (id == Display.DEFAULT_DISPLAY) {
                    resize();
                    handler.postDelayed(ObsCapture::resize, 400);
                    handler.postDelayed(ObsCapture::resize, 1500);
                }
            }
        }, handler);
    }

    public static void startVideo() {
        handler.post(() -> {
            videoWanted = true;
            apply();
        });
    }

    public static void stopVideo() {
        handler.post(() -> {
            videoWanted = false;
            apply();
        });
    }

    public static void startAudio() {
        handler.post(() -> {
            audioWanted = true;
            if (!hasPermission(false)) {
                ObsActivity.askMicrophone();
            }
            apply();
        });
    }

    public static void stopAudio() {
        handler.post(() -> {
            audioWanted = false;
            apply();
        });
    }

    public static void keepAlive(boolean active) {
        handler.post(() -> {
            try {
                Intent intent = new Intent(context, KeepAliveService.class);
                if (active) {
                    context.startForegroundService(intent);
                    requestBatteryExemption();
                } else {
                    context.stopService(intent);
                }
            } catch (RuntimeException error) {
                Log.w(TAG, "Could not change the keep-alive service", error);
            }
        });
    }

    private static void requestBatteryExemption() {
        PowerManager power = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
        if (power == null || power.isIgnoringBatteryOptimizations(context.getPackageName())) {
            return;
        }

        android.content.SharedPreferences preferences = context.getSharedPreferences("keepalive", Context.MODE_PRIVATE);
        if (preferences.getBoolean("battery_asked", false)) {
            return;
        }
        preferences.edit().putBoolean("battery_asked", true).apply();

        try {
            Intent intent = new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:" + context.getPackageName()));
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(intent);
        } catch (RuntimeException error) {
            Log.w(TAG, "Could not ask for the battery exemption", error);
        }
    }

    public static void requestAccess() {
        handler.post(() -> {
            denied = false;
            apply();
        });
    }

    public static int displayRotation() {
        DisplayManager manager = (DisplayManager) context.getSystemService(Context.DISPLAY_SERVICE);
        switch (manager.getDisplay(Display.DEFAULT_DISPLAY).getRotation()) {
            case Surface.ROTATION_90:
                return 90;
            case Surface.ROTATION_180:
                return 180;
            case Surface.ROTATION_270:
                return 270;
            default:
                return 0;
        }
    }

    static void refresh() {
        handler.post(ObsCapture::apply);
    }

    public static void browserCreate(long id, String url, String css, int width, int height, int fps,
            boolean shutdown) {
        BrowserHost.create(id, url, css, width, height, fps, shutdown);
    }

    public static void browserUpdate(long id, String url, String css, int width, int height, int fps,
            boolean shutdown) {
        BrowserHost.update(id, url, css, width, height, fps, shutdown);
    }

    public static void browserRefresh(long id) {
        BrowserHost.refresh(id);
    }

    public static void browserInput(long id, int kind, int a, int b, int c, int d, String text) {
        BrowserHost.input(id, kind, a, b, c, d, text);
    }

    public static void browserVisible(long id, boolean visible) {
        BrowserHost.visible(id, visible);
    }

    public static void browserDestroy(long id) {
        BrowserHost.destroy(id);
    }

    public static boolean hasPermission(boolean camera) {
        return context.checkSelfPermission(camera ? Manifest.permission.CAMERA : Manifest.permission.RECORD_AUDIO)
                == PackageManager.PERMISSION_GRANTED;
    }

    public static void askPermission(boolean camera) {
        if (camera) {
            ObsActivity.askCamera();
        } else {
            ObsActivity.askMicrophone();
        }
    }

    static void permissionResult(boolean camera) {
        if (camera && hasPermission(true)) {
            nativePermissionGranted(true);
        }
    }

    static void projectionDenied() {
        handler.post(() -> {
            requesting = false;
            denied = true;
        });
    }

    static void projectionReady(MediaProjection value) {
        handler.post(() -> projectionReadyOnWorker(value));
    }

    private static void projectionReadyOnWorker(MediaProjection value) {
        requesting = false;
        projection = value;
        projection.registerCallback(new MediaProjection.Callback() {
            @Override
            public void onCapturedContentResize(int contentWidth, int contentHeight) {
                if (projection == value && videoActive && contentWidth > 0 && contentHeight > 0) {
                    resizeTo(captureSize(contentWidth, contentHeight));
                }
            }

            @Override
            public void onStop() {
                if (projection != value) {
                    return;
                }
                release();
                denied = true;
            }
        }, handler);
        apply();
    }

    private static DisplayMetrics metrics() {
        DisplayManager manager = (DisplayManager) context.getSystemService(Context.DISPLAY_SERVICE);
        DisplayMetrics result = new DisplayMetrics();
        manager.getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(result);
        return result;
    }

    private static int[] captureSize(DisplayMetrics current) {
        return captureSize(current.widthPixels, current.heightPixels);
    }

    private static int[] captureSize(int pixelsWide, int pixelsHigh) {
        int limit = nativeCaptureLimit();
        int longEdge = Math.max(pixelsWide, pixelsHigh);
        float scale = limit > 0 && longEdge > limit ? (float) limit / longEdge : 1f;
        int w = Math.max(2, Math.round(pixelsWide * scale) & ~1);
        int h = Math.max(2, Math.round(pixelsHigh * scale) & ~1);
        return new int[] {w, h};
    }

    private static void apply() {
        if (!videoWanted && !audioWanted) {
            release();
            return;
        }

        if (projection == null) {
            if (videoWanted && !requesting && !denied) {
                requesting = true;
                Intent intent = new Intent(context, ProjectionActivity.class);
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                context.startActivity(intent);
            }
            return;
        }

        if (videoWanted && !videoActive) {
            startDisplay();
        } else if (!videoWanted && videoActive) {
            virtualDisplay.setSurface(null);
            videoActive = false;
        }

        boolean canRecord = context.checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                == PackageManager.PERMISSION_GRANTED;
        if (audioWanted && canRecord && audioThread == null) {
            audioThread = new AudioThread(projection);
            audioThread.start();
        } else if (!audioWanted) {
            stopAudioThread();
        }
    }

    private static void startDisplay() {
        startDisplay(captureSize(metrics()));
    }

    private static void startDisplay(int[] size) {
        DisplayMetrics current = metrics();
        width = size[0];
        height = size[1];

        Surface surface = nativeCreateSurface(width, height);
        if (surface == null) {
            return;
        }

        if (virtualDisplay == null) {
            virtualDisplay = projection.createVirtualDisplay("OBS", width, height, current.densityDpi,
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, handler);
        } else {
            virtualDisplay.resize(width, height, current.densityDpi);
            virtualDisplay.setSurface(surface);
        }
        videoActive = true;
    }

    private static void resize() {
        if (!videoActive) {
            return;
        }

        resizeTo(captureSize(metrics()));
    }

    private static void resizeTo(int[] size) {
        if (!videoActive || virtualDisplay == null) {
            return;
        }

        if (size[0] == width && size[1] == height) {
            return;
        }

        virtualDisplay.setSurface(null);
        startDisplay(size);
    }

    private static void stopAudioThread() {
        if (audioThread == null) {
            return;
        }

        AudioThread stopping = audioThread;
        audioThread = null;
        stopping.running = false;
        stopping.halt();
        stopping.interrupt();
        try {
            stopping.join(1500);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
        }
    }

    private static void release() {
        stopAudioThread();
        videoActive = false;

        if (virtualDisplay != null) {
            virtualDisplay.release();
            virtualDisplay = null;
        }

        if (projection != null) {
            MediaProjection old = projection;
            projection = null;
            old.stop();
            context.stopService(new Intent(context, CaptureService.class));
        }
    }

    private static final class AudioThread extends Thread {
        private final MediaProjection source;
        volatile boolean running = true;
        private volatile AudioRecord active;

        AudioThread(MediaProjection source) {
            this.source = source;
        }

        void halt() {
            AudioRecord record = active;
            if (record == null) {
                return;
            }
            try {
                record.stop();
            } catch (IllegalStateException error) {
                Log.w(TAG, "Audio capture was already stopped", error);
            }
        }

        @Override
        public void run() {
            AudioRecord record;
            try {
                AudioPlaybackCaptureConfiguration config = new AudioPlaybackCaptureConfiguration.Builder(source)
                        .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                        .addMatchingUsage(AudioAttributes.USAGE_GAME)
                        .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                        .build();
                AudioFormat format = new AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                        .build();
                record = new AudioRecord.Builder()
                        .setAudioFormat(format)
                        .setBufferSizeInBytes(SAMPLE_RATE * 8 / 5)
                        .setAudioPlaybackCaptureConfig(config)
                        .build();
                record.startRecording();
                active = record;
            } catch (SecurityException | UnsupportedOperationException | IllegalStateException error) {
                Log.e(TAG, "Failed to capture device audio", error);
                return;
            }

            ByteBuffer buffer = ByteBuffer.allocateDirect(480 * 8).order(ByteOrder.nativeOrder());
            while (running) {
                buffer.clear();
                int bytes = record.read(buffer, buffer.capacity(), AudioRecord.READ_BLOCKING);
                if (bytes < 0) {
                    break;
                }
                nativeAudio(buffer, bytes / 8, SAMPLE_RATE);
            }

            active = null;
            try {
                record.stop();
            } catch (IllegalStateException error) {
                Log.w(TAG, "Audio capture was already stopped", error);
            }
            record.release();
        }
    }
}
