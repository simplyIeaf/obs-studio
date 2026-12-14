package com.obsproject.studio;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

public class StartupActivity extends Activity {
    private static final int REQUEST_STORAGE = 1;
    private static final int REQUEST_PERMISSIONS = 2;

    private boolean storageAsked;
    private boolean permissionsAsked;
    private boolean launched;
    private TextView status;

    static View buildSplash(android.content.Context context, TextView[] statusOut) {
        float density = context.getResources().getDisplayMetrics().density;

        LinearLayout column = new LinearLayout(context);
        column.setOrientation(LinearLayout.VERTICAL);
        column.setGravity(Gravity.CENTER);

        ImageView logo = new ImageView(context);
        logo.setImageResource(context.getResources().getIdentifier("obs_icon", "drawable", context.getPackageName()));
        int size = (int) (96 * density);
        column.addView(logo, new LinearLayout.LayoutParams(size, size));

        TextView label = new TextView(context);
        label.setText("OBS Studio");
        label.setTextColor(Color.WHITE);
        label.setTextSize(22);
        label.setTypeface(Typeface.DEFAULT_BOLD);
        label.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams labelParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        labelParams.topMargin = (int) (16 * density);
        column.addView(label, labelParams);

        TextView status = new TextView(context);
        status.setText("Loading");
        status.setTextColor(0xFFB0B0B8);
        status.setTextSize(14);
        status.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams statusParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        statusParams.topMargin = (int) (6 * density);
        column.addView(status, statusParams);

        ProgressBar progress = new ProgressBar(context);
        progress.setIndeterminate(true);
        LinearLayout.LayoutParams progressParams = new LinearLayout.LayoutParams((int) (40 * density),
                (int) (40 * density));
        progressParams.topMargin = (int) (20 * density);
        column.addView(progress, progressParams);

        FrameLayout root = new FrameLayout(context);
        root.setBackgroundColor(0xFF17171A);
        root.addView(column, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER));
        root.setClickable(true);

        if (statusOut != null && statusOut.length > 0) {
            statusOut[0] = status;
        }
        return root;
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        TextView[] holder = new TextView[1];
        setContentView(buildSplash(this, holder));
        status = holder[0];

        if (!isTaskRoot() && getIntent() != null && getIntent().hasCategory(Intent.CATEGORY_LAUNCHER)
                && Intent.ACTION_MAIN.equals(getIntent().getAction())) {
            finish();
            return;
        }

        advance();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        advance();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        advance();
    }

    private void advance() {
        if (launched || isFinishing()) {
            return;
        }

        if (Build.VERSION.SDK_INT >= 30) {
            if (!storageAsked && !android.os.Environment.isExternalStorageManager()) {
                storageAsked = true;
                status.setText("Allow access to files to store your recordings and settings");
                try {
                    startActivityForResult(new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                            Uri.parse("package:" + getPackageName())), REQUEST_STORAGE);
                    return;
                } catch (RuntimeException error) {
                    android.util.Log.w("obs", "Could not open the all files access settings", error);
                }
            }
        } else if (!permissionsAsked && checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE)
                != PackageManager.PERMISSION_GRANTED) {
            permissionsAsked = true;
            requestPermissions(new String[] {Manifest.permission.WRITE_EXTERNAL_STORAGE}, REQUEST_PERMISSIONS);
            return;
        }

        if (Build.VERSION.SDK_INT >= 33 && !permissionsAsked
                && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            permissionsAsked = true;
            requestPermissions(new String[] {Manifest.permission.POST_NOTIFICATIONS}, REQUEST_PERMISSIONS);
            return;
        }

        launched = true;
        status.setText("Preparing files");
        final android.content.Context context = getApplicationContext();
        new Thread(() -> {
            DataSetup.prepare(context);
            runOnUiThread(() -> {
                if (isFinishing()) {
                    return;
                }
                Intent intent = new Intent(this, ObsActivity.class);
                intent.addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION);
                startActivity(intent);
                overridePendingTransition(0, 0);
                finish();
            });
        }, "obs-setup").start();
    }
}
