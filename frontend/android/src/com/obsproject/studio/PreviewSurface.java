package com.obsproject.studio;

import android.graphics.SurfaceTexture;
import android.util.LongSparseArray;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;

public final class PreviewSurface {
    private static final LongSparseArray<TextureView> views = new LongSparseArray<>();

    private static native void nativeSurfaceAvailable(long id, Surface surface);

    private static final android.os.Handler RELEASER = new android.os.Handler(android.os.Looper.getMainLooper());

    private static native void nativeSurfaceDestroyed(long id);

    public static void attach(final View parent, final long id) {
        ObsActivity.runOnUi(() -> {
            remove(id);
            if (!(parent instanceof ViewGroup)) {
                return;
            }

            TextureView view = new TextureView(parent.getContext());
            view.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
                @Override
                public void onSurfaceTextureAvailable(SurfaceTexture texture, int width, int height) {
                    Surface surface = new Surface(texture);
                    nativeSurfaceAvailable(id, surface);
                    surface.release();
                }

                @Override
                public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int width, int height) {
                }

                @Override
                public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
                    nativeSurfaceDestroyed(id);
                    RELEASER.postDelayed(texture::release, 1500);
                    return false;
                }

                @Override
                public void onSurfaceTextureUpdated(SurfaceTexture texture) {
                }
            });

            views.put(id, view);
            ((ViewGroup) parent).addView(view, new ViewGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        });
    }

    public static void detach(final long id) {
        ObsActivity.runOnUi(() -> remove(id));
    }

    private static void remove(long id) {
        TextureView view = views.get(id);
        if (view == null) {
            return;
        }

        views.remove(id);
        if (view.getParent() instanceof ViewGroup) {
            ((ViewGroup) view.getParent()).removeView(view);
        }
    }
}
