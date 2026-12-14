package com.obsproject.studio;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.os.Handler;
import android.os.Looper;
import android.view.MotionEvent;
import android.view.View;
import android.webkit.ConsoleMessage;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.FrameLayout;

import org.json.JSONObject;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.HashMap;

final class BrowserHost {
    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final HashMap<Long, Page> pages = new HashMap<>();

    private BrowserHost() {
    }

    static void create(long id, String url, String css, int width, int height, int fps, boolean shutdown) {
        handler.post(() -> {
            Page old = pages.remove(id);
            if (old != null) {
                old.destroy();
            }
            Page page = new Page(id);
            pages.put(id, page);
            page.configure(url, css, width, height, fps, shutdown);
            page.start();
        });
    }

    static void update(long id, String url, String css, int width, int height, int fps, boolean shutdown) {
        handler.post(() -> {
            Page page = pages.get(id);
            if (page != null) {
                page.configure(url, css, width, height, fps, shutdown);
                page.apply();
            }
        });
    }

    static void refresh(long id) {
        handler.post(() -> {
            Page page = pages.get(id);
            if (page != null) {
                page.reload();
            }
        });
    }

    static void visible(long id, boolean visible) {
        handler.post(() -> {
            Page page = pages.get(id);
            if (page != null) {
                page.setVisible(visible);
            }
        });
    }

    static void destroy(long id) {
        handler.post(() -> {
            Page page = pages.remove(id);
            if (page != null) {
                page.destroy();
            }
        });
    }

    private static final class OffscreenWebView extends WebView {
        OffscreenWebView(android.content.Context context) {
            super(context);
            setFocusable(false);
            setFocusableInTouchMode(false);
            setClickable(false);
        }

        @Override
        public boolean dispatchTouchEvent(MotionEvent event) {
            return false;
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            return false;
        }
    }

    private static final class Page {
        private final long id;
        private String url = "";
        private String css = "";
        private int width = 800;
        private int height = 600;
        private int fps = 30;
        private boolean shutdown;
        private boolean visible = true;
        private boolean running;
        private boolean loaded;
        private String loadedUrl;
        private WebView view;
        private Bitmap bitmap;
        private Canvas canvas;
        private ByteBuffer buffer;
        private final Runnable tick = this::frame;

        Page(long id) {
            this.id = id;
        }

        void configure(String url, String css, int width, int height, int fps, boolean shutdown) {
            this.url = url;
            this.css = css;
            this.width = Math.max(1, width);
            this.height = Math.max(1, height);
            this.fps = Math.max(1, fps);
            this.shutdown = shutdown;
        }

        void start() {
            ObsActivity activity = ObsActivity.current();
            if (activity == null) {
                handler.postDelayed(this::start, 200);
                return;
            }

            if (view != null) {
                return;
            }

            view = new OffscreenWebView(activity);
            WebSettings settings = view.getSettings();
            settings.setJavaScriptEnabled(true);
            settings.setDomStorageEnabled(true);
            settings.setDatabaseEnabled(true);
            settings.setMediaPlaybackRequiresUserGesture(false);
            settings.setAllowFileAccess(true);
            settings.setAllowFileAccessFromFileURLs(true);
            settings.setAllowUniversalAccessFromFileURLs(true);
            settings.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
            settings.setSupportZoom(false);
            settings.setUseWideViewPort(false);
            settings.setLoadWithOverviewMode(false);
            view.setBackgroundColor(0);
            view.setAlpha(0.01f);
            view.setVerticalScrollBarEnabled(false);
            view.setHorizontalScrollBarEnabled(false);
            view.setOverScrollMode(View.OVER_SCROLL_NEVER);
            view.setWebChromeClient(new WebChromeClient() {
                @Override
                public boolean onConsoleMessage(ConsoleMessage message) {
                    return true;
                }
            });
            view.setWebViewClient(new WebViewClient() {
                @Override
                public void onPageFinished(WebView page, String address) {
                    injectCss();
                }
            });

            activity.addContentView(view, new FrameLayout.LayoutParams(width, height));
            resizeBuffers();
            running = true;
            apply();
            handler.post(tick);
        }

        private void resizeBuffers() {
            if (bitmap != null && bitmap.getWidth() == width && bitmap.getHeight() == height) {
                return;
            }

            if (bitmap != null) {
                bitmap.recycle();
            }
            bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
            canvas = new Canvas(bitmap);
            buffer = ByteBuffer.allocateDirect(width * height * 4).order(ByteOrder.nativeOrder());
        }

        void apply() {
            if (view == null) {
                return;
            }

            FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(width, height);
            view.setLayoutParams(params);
            view.setTranslationX(-(width - 1));
            resizeBuffers();

            if (shutdown && !visible) {
                return;
            }

            if (!loaded || !url.equals(loadedUrl)) {
                load();
            } else {
                injectCss();
            }
        }

        private void load() {
            loaded = true;
            loadedUrl = url;
            view.onResume();
            view.loadUrl(url.isEmpty() ? "about:blank" : url);
        }

        void reload() {
            if (view == null) {
                return;
            }
            view.clearCache(true);
            load();
        }

        void setVisible(boolean value) {
            visible = value;
            if (view == null || !shutdown) {
                return;
            }

            if (value) {
                if (!loaded) {
                    load();
                }
            } else {
                loaded = false;
                view.loadUrl("about:blank");
                view.onPause();
            }
        }

        private void injectCss() {
            if (view == null) {
                return;
            }

            String script = "(function(){var old=document.getElementById('obs-custom-css');"
                    + "if(old){old.remove();}var s=document.createElement('style');s.id='obs-custom-css';"
                    + "s.textContent=" + JSONObject.quote(css) + ";"
                    + "(document.head||document.documentElement).appendChild(s);})();";
            view.evaluateJavascript(script, null);
        }

        private void frame() {
            if (!running) {
                return;
            }

            handler.postDelayed(tick, Math.max(1, 1000 / fps));

            if (view == null || view.getWidth() <= 0 || view.getHeight() <= 0 || (shutdown && !visible)) {
                return;
            }

            bitmap.eraseColor(0);
            view.draw(canvas);
            buffer.clear();
            bitmap.copyPixelsToBuffer(buffer);
            ObsCapture.nativeBrowserFrame(id, buffer, width, height);
        }

        void destroy() {
            running = false;
            handler.removeCallbacks(tick);

            if (view != null) {
                if (view.getParent() instanceof android.view.ViewGroup) {
                    ((android.view.ViewGroup) view.getParent()).removeView(view);
                }
                view.destroy();
                view = null;
            }

            if (bitmap != null) {
                bitmap.recycle();
                bitmap = null;
            }
        }
    }
}
