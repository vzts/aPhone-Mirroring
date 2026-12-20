package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.FakeContext;
import com.genymobile.scrcpy.device.Device;
import com.genymobile.scrcpy.display.DisplayInfo;
import com.genymobile.scrcpy.model.Position;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.wrappers.ServiceManager;

import android.app.KeyguardManager;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.hardware.HardwareBuffer;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.view.MotionEvent;
import android.provider.Settings;
import android.view.WindowManager;
import android.view.SurfaceControl;

import java.nio.ByteBuffer;

/**
 * A session-owned, input-free surface on the physical display. Normal motion
 * reuses the same coordinates as input. A visual hint never injects an event.
 * Only the worker touches SurfaceFlinger, even on a high-rate mouse.
 */
public final class PhoneCursor {
    private final int displayId;
    private final HandlerThread thread = new HandlerThread("aphone-cursor");
    private final Handler handler;
    private final Runnable tick = this::render;
    private boolean following;
    private boolean reduced;
    private boolean queued;
    private boolean stopped;
    private boolean invalidate;
    private float x, y, endX, endY;
    private long start, duration, pressed = -1000;

    private SurfaceControl layer;
    private HardwareBuffer sprite;
    private SurfaceControl.Transaction tx;
    private KeyguardManager keyguard;
    private DisplayInfo display;
    private long nextGuard;
    private boolean allowed;
    private boolean visible;
    private float previousScale;
    private int side;
    private float density;
    private float previousX, previousY;
    private int flipX = 1, flipY = 1;
    private final Path face = new Path();

    public PhoneCursor(int id) {
        displayId = id;
        face.moveTo(0, 0);
        face.cubicTo(2, -1.9f, 22, 6, 26.8f, 8.3f);
        face.cubicTo(31, 10.4f, 30.5f, 14.3f, 26, 15.4f);
        face.cubicTo(19, 17, 18, 17.2f, 16.4f, 21.2f);
        face.lineTo(14, 26.8f);
        face.cubicTo(12.5f, 30.8f, 8.5f, 30.8f, 6.7f, 26);
        face.cubicTo(4.4f, 20, -2, 2, 0, 0);
        face.close();
        thread.start();
        handler = new Handler(thread.getLooper());
    }

    // Wire coordinates are unsigned fractions of the video bounds. Mode 2
    // describes an external tap/swipe, with no corresponding scrcpy input.
    public synchronized void hint(byte[] bytes) {
        ByteBuffer data = ByteBuffer.wrap(bytes);
        if (stopped) {
            return;
        }
        int flags = data.get() & 255;
        int mode = flags & 127;
        reduced = (flags & 128) != 0;
        following = mode == 1 || mode == 3;
        if (!following && mode != 2) {
            // Hide on exit but retain the tiny immutable sprite for re-entry.
            start = duration = 0;
            pressed = -1000;
            schedule();
            return;
        }
        x = (data.getShort() & 65535) / 65535f;
        y = (data.getShort() & 65535) / 65535f;
        endX = (data.getShort() & 65535) / 65535f;
        endY = (data.getShort() & 65535) / 65535f;
        duration = mode == 2 ? Math.min(10000, data.getShort() & 65535) : 0;
        if (reduced && mode == 2) {
            x = endX;
            y = endY;
            duration = 0;
        }
        start = SystemClock.uptimeMillis();
        if (mode != 1) {
            pressed = start;
        }
        schedule();
    }

    public synchronized void motion(Position position, int action) {
        if (!following || stopped) {
            return;
        }
        int width = position.getScreenSize().getWidth();
        int height = position.getScreenSize().getHeight();
        if (width < 1 || height < 1) {
            return;
        }
        x = (position.getPoint().getX() + 0.5f) / width;
        y = (position.getPoint().getY() + 0.5f) / height;
        duration = 0;
        start = SystemClock.uptimeMillis();
        if (action == MotionEvent.ACTION_DOWN) {
            pressed = start;
        }
        schedule();
    }

    public synchronized void reset() {
        // A same-size rotation may not generate another Mac mouse-enter.
        // An explicit hide has already cleared following in hint().
        invalidate = true;
        start = 0;
        duration = 0;
        pressed = -1000;
        schedule();
    }

    public synchronized void close() {
        if (stopped) {
            return;
        }
        stopped = true;
        handler.removeCallbacksAndMessages(null);
        handler.post(this::release);
        thread.quitSafely();
    }

    private void schedule() {
        if (!queued && !stopped) {
            queued = true;
            handler.removeCallbacks(tick);
            handler.post(tick);
        }
    }

    // The shell server cannot open an Activity window. Supply real ownership
    // and the same input policy as a translucent, non-touchable app overlay.
    // This is platform API. If it is unavailable the layer must stay hidden.
    private void configureInput() throws ReflectiveOperationException {
        Class<?> handle = Class.forName("android.view.InputWindowHandle");
        Object info = handle.getConstructor(Class.forName("android.view.InputApplicationHandle"), int.class)
                .newInstance(null, displayId);
        Class<?> config = Class.forName("android.os.InputConfig");
        int flags = config.getField("NO_INPUT_CHANNEL").getInt(null) | config.getField("NOT_FOCUSABLE").getInt(null)
                | config.getField("NOT_TOUCHABLE").getInt(null);
        handle.getField("inputConfig").setInt(info, flags);
        handle.getField("name").set(info, "aPhone Mirroring Cursor");
        handle.getField("packageName").set(info, FakeContext.PACKAGE_NAME);
        handle.getField("ownerUid").setInt(info, android.os.Process.myUid());
        handle.getField("ownerPid").setInt(info, android.os.Process.myPid());
        handle.getField("scaleFactor").setFloat(info, 1f);
        handle.getField("layoutParamsType").setInt(info, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY);
        int mode = Class.forName("android.gui.TouchOcclusionMode").getField("USE_OPACITY").getInt(null);
        handle.getField("touchOcclusionMode").setInt(info, mode);
        tx.getClass().getMethod("setInputWindowInfo", SurfaceControl.class, handle).invoke(tx, layer, info);
    }

    private void open() throws Exception {
        FakeContext context = FakeContext.get();
        Context shell = context.getBaseContext().createPackageContext(FakeContext.PACKAGE_NAME, 0);
        if (!Settings.canDrawOverlays(shell)) {
            throw new SecurityException("Overlay unavailable");
        }
        // Read Android's configured limit without changing the user's policy.
        float limit = Settings.Global.getFloat(context.getContentResolver(), "maximum_obscuring_opacity_for_touch", 0.8f);
        if (!(limit > 0 && limit <= 1)) {
            throw new IllegalStateException("Invalid overlay opacity limit");
        }
        display = ServiceManager.getDisplayManager().getDisplayInfo(displayId);
        density = Math.max(1f, Math.min(4f, display.getDpi() / 160f));
        side = (int) Math.ceil(34 * density);
        sprite = createSprite();
        // Attach exactly one buffer. Surface.lockCanvas() would create a
        // separate BLAST child with its own, blocking occlusion policy.
        layer = new SurfaceControl.Builder().setName("aPhone Mirroring Cursor")
                .setBufferSize(side, side).setFormat(PixelFormat.RGBA_8888).setHidden(true).build();
        tx = new SurfaceControl.Transaction();
        configureInput();
        if (display.getLayerStack() != 0) {
            tx.getClass().getMethod("setLayerStack", SurfaceControl.class, int.class).invoke(tx, layer, display.getLayerStack());
        }
        tx.setLayer(layer, 100000).setAlpha(layer, Math.min(0.74f, limit * 0.95f)).setBuffer(layer, sprite);
    }

    private void render() {
        long now = SystemClock.uptimeMillis();
        float u, v, pulse;
        boolean reset;
        long remaining, life;
        synchronized (this) {
            if (stopped) {
                return;
            }
            queued = false;
            reset = invalidate;
            invalidate = false;
            remaining = start + duration - now;
            life = start == 0 ? 0 : remaining + 2400;
            float f = duration == 0 ? 0 : Math.min(1, Math.max(0, (now - start) / (float) duration));
            u = x + (endX - x) * f;
            v = y + (endY - y) * f;
            pulse = reduced ? 1 : (now - pressed) / 320f;
        }
        try {
            if (reset) {
                release();
                nextGuard = 0;
            }
            if (life > 0 && now >= nextGuard) {
                if (keyguard == null) {
                    keyguard = (KeyguardManager) FakeContext.get().getSystemService(Context.KEYGUARD_SERVICE);
                }
                allowed = !keyguard.isKeyguardLocked() && Device.isScreenOn(displayId);
                nextGuard = now + 200;
            }
            if (!allowed || life <= 0 || u < 0 || v < 0 || u > 1 || v > 1) {
                if (visible) {
                    tx.setVisibility(layer, false).apply();
                    visible = false;
                }
                return;
            }
            if (layer == null) {
                open();
            }
            int width = display.getSize().getWidth(), height = display.getSize().getHeight();
            float px = Math.round((width - 1) * u), py = Math.round((height - 1) * v);
            // The entire surface stays beside the contact, even at the
            // screen edges. Only scale and position change during a press.
            int sx = width - px < (flipX == 1 ? 36 : 43) * density ? -1 : 1;
            int sy = height - py < (flipY == 1 ? 36 : 43) * density ? -1 : 1;
            float scale = 1 - 0.18f * Math.max(0, 1 - Math.abs(pulse - 0.24f) * 4);
            boolean animating = remaining > 0 || pulse < 0.5f;
            if (!visible || px != previousX || py != previousY || scale != previousScale) {
                if (!visible || sx != flipX || sy != flipY) {
                    int transform = sx < 0 ? SurfaceControl.BUFFER_TRANSFORM_MIRROR_HORIZONTAL : 0;
                    if (sy < 0) {
                        transform |= SurfaceControl.BUFFER_TRANSFORM_MIRROR_VERTICAL;
                    }
                    tx.setBufferTransform(layer, transform);
                }
                if (!visible || scale != previousScale) {
                    tx.setScale(layer, scale, scale);
                }
                if (!visible) {
                    tx.setVisibility(layer, true);
                }
                float left = sx < 0 ? px - side * scale - 2 : px + 2;
                float top = sy < 0 ? py - side * scale - 2 : py + 2;
                tx.setPosition(layer, left, top).apply();
                flipX = sx;
                flipY = sy;
                previousScale = scale;
                previousX = px;
                previousY = py;
                visible = true;
            }
            synchronized (this) {
                if (!queued && !stopped) {
                    handler.postDelayed(tick, Math.min(life, animating ? 16 : 200));
                }
            }
        } catch (Exception | LinkageError | AssertionError failure) {
            // Do not tear down input or video on devices without a usable surface.
            Ln.w("Phone cursor unavailable (" + failure.getClass().getSimpleName() + ")");
            close();
        }
    }

    private HardwareBuffer createSprite() {
        Bitmap source = Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888);
        Canvas c = new Canvas(source);
        c.scale(density, density);
        c.translate(2, 2);
        Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        paint.setStyle(Paint.Style.STROKE);
        paint.setStrokeJoin(Paint.Join.ROUND);
        paint.setColor(0xba041721);
        paint.setStrokeWidth(3.8f);
        c.drawPath(face, paint);
        paint.setStrokeWidth(2.4f);
        paint.setColor(Color.WHITE);
        c.drawPath(face, paint);
        paint.setStyle(Paint.Style.FILL);
        paint.setColor(0xff38ffb2);
        c.drawPath(face, paint);
        paint.setColor(0xff041721);
        c.drawOval(6.3f, 8, 10, 14, paint);
        c.drawOval(13.5f, 8, 17.2f, 14, paint);
        paint.setColor(Color.WHITE);
        c.drawCircle(8, 9.8f, 0.8f, paint);
        c.drawCircle(15.2f, 9.8f, 0.8f, paint);
        Bitmap hardware = source.copy(Bitmap.Config.HARDWARE, false);
        source.recycle();
        HardwareBuffer result = hardware.getHardwareBuffer();
        hardware.recycle();
        if (result == null) {
            throw new IllegalStateException("No cursor buffer");
        }
        return result;
    }

    private void release() {
        visible = false;
        if (tx != null) {
            try {
                tx.setVisibility(layer, false).reparent(layer, null).apply();
            } catch (RuntimeException ignored) {
                // Releasing the last handle also drops the session-owned layer.
            }
            tx.close();
            tx = null;
        }
        if (layer != null) {
            layer.release();
            layer = null;
        }
        if (sprite != null) {
            sprite.close();
            sprite = null;
        }
    }
}
