package com.obsproject.studio;

import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.res.AssetManager;
import android.os.Build;
import android.os.Environment;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.Arrays;

final class DataSetup {
    private static final String TAG = "obs";

    private DataSetup() {
    }

    static boolean hasAllFilesAccess(Context context) {
        if (Build.VERSION.SDK_INT >= 30) {
            return Environment.isExternalStorageManager();
        }
        return context.checkSelfPermission(android.Manifest.permission.WRITE_EXTERNAL_STORAGE)
                == PackageManager.PERMISSION_GRANTED;
    }

    static File dataDirectory(Context context) {
        File shared = new File(Environment.getExternalStorageDirectory(), context.getPackageName());
        if (hasAllFilesAccess(context) && (shared.isDirectory() || shared.mkdirs()) && shared.canWrite()) {
            return shared;
        }

        File external = context.getExternalFilesDir(null);
        if (external != null && (external.isDirectory() || external.mkdirs())) {
            return external;
        }
        return context.getFilesDir();
    }

    static File videoDirectory(Context context) {
        File videos = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES);
        if (hasAllFilesAccess(context) && (videos.isDirectory() || videos.mkdirs()) && videos.canWrite()) {
            return videos;
        }
        return context.getExternalFilesDir(Environment.DIRECTORY_MOVIES);
    }

    static File pluginCache(Context context) {
        return new File(context.getFilesDir(), "plugin-cache");
    }

    static void prepare(Context context) {
        extractAssets(context);

        File data = dataDirectory(context);
        migrateConfig(data);
        File plugins = new File(data, "plugins");
        if (!plugins.isDirectory()) {
            plugins.mkdirs();
        }
        syncPlugins(plugins, pluginCache(context));
    }

    private static void migrateConfig(File data) {
        File legacy = new File(data, ".config/obs-studio");
        File target = new File(data, "obs-studio");
        if (legacy.isDirectory() && !target.exists()) {
            if (!legacy.renameTo(target)) {
                Log.w(TAG, "Could not move the configuration out of the hidden folder");
            }
        }
    }

    private static void extractAssets(Context context) {
        try {
            PackageInfo info = context.getPackageManager().getPackageInfo(context.getPackageName(), 0);
            byte[] stamp = Long.toString(info.lastUpdateTime).getBytes(StandardCharsets.UTF_8);
            File target = new File(context.getFilesDir(), "obs");
            File marker = new File(context.getFilesDir(), "obs.stamp");

            if (marker.isFile() && target.isDirectory()
                    && Arrays.equals(Files.readAllBytes(marker.toPath()), stamp)) {
                return;
            }

            delete(target);
            copyAssets(context.getAssets(), "obs", target);
            Files.write(marker.toPath(), stamp);
        } catch (IOException | PackageManager.NameNotFoundException error) {
            Log.e(TAG, "Failed to extract the OBS data files", error);
        }
    }

    private static void syncPlugins(File source, File cache) {
        File[] entries = source.listFiles();
        delete(cache);
        if (entries == null || entries.length == 0) {
            return;
        }

        for (File entry : entries) {
            if (!entry.isDirectory()) {
                continue;
            }
            try {
                copyTree(entry, new File(cache, entry.getName()));
            } catch (IOException error) {
                Log.w(TAG, "Could not stage plugin " + entry.getName(), error);
            }
        }
        lock(cache);
    }

    private static void copyTree(File source, File target) throws IOException {
        if (source.isDirectory()) {
            if (!target.isDirectory() && !target.mkdirs()) {
                throw new IOException("Could not create " + target);
            }
            File[] children = source.listFiles();
            if (children != null) {
                for (File child : children) {
                    copyTree(child, new File(target, child.getName()));
                }
            }
            return;
        }
        Files.copy(source.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
    }

    private static void lock(File file) {
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) {
                lock(child);
            }
        }
        file.setReadable(true, false);
        file.setExecutable(true, false);
        if (file.isFile()) {
            file.setWritable(false, false);
        }
    }

    static void delete(File file) {
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) {
                delete(child);
            }
        }
        if (file.exists()) {
            file.setWritable(true, true);
            if (!file.delete()) {
                Log.w(TAG, "Could not delete " + file);
            }
        }
    }

    private static void copyAssets(AssetManager assets, String source, File target) throws IOException {
        String[] children = assets.list(source);

        if (children != null && children.length > 0) {
            if (!target.isDirectory() && !target.mkdirs()) {
                throw new IOException("Could not create " + target);
            }
            for (String child : children) {
                copyAssets(assets, source + "/" + child, new File(target, child));
            }
            return;
        }

        try (InputStream input = assets.open(source); OutputStream output = new FileOutputStream(target)) {
            byte[] buffer = new byte[65536];
            int length;
            while ((length = input.read(buffer)) > 0) {
                output.write(buffer, 0, length);
            }
        }
    }
}
