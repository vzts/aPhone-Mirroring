package com.genymobile.scrcpy.control;

import com.genymobile.scrcpy.FakeContext;
import com.genymobile.scrcpy.device.Device;
import com.genymobile.scrcpy.display.DisplayInfo;
import com.genymobile.scrcpy.model.Position;
import com.genymobile.scrcpy.util.Ln;
import com.genymobile.scrcpy.wrappers.ServiceManager;

import android.app.KeyguardManager;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.PorterDuff;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.view.MotionEvent;
import android.view.Surface;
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
    private long start, duration, pressed = -1000, lastDrag = -1000;

    private SurfaceControl layer;
    private Surface surface;
    private SurfaceControl.Transaction tx;
    private KeyguardManager keyguard;
    private DisplayInfo display;
    private long nextGuard;
    private boolean allowed;
    private boolean visible;
    private boolean animated;
    private int half;
    private float density;
    private float previousX, previousY;
    private int flipX = 1, flipY = 1;
    private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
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
            reset();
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
        } else if (action == MotionEvent.ACTION_MOVE) {
            lastDrag = start;
        }
        schedule();
    }

    public synchronized void reset() {
        // A same-size rotation may not generate another Mac mouse-enter.
        // An explicit hide has already cleared following in hint().
        invalidate = true;
        start = 0;
        duration = 0;
        pressed = lastDrag = -1000;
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

    private void open() throws ReflectiveOperationException {
        display = ServiceManager.getDisplayManager().getDisplayInfo(displayId);
        density = Math.max(1f, Math.min(4f, display.getDpi() / 160f));
        half = (int) Math.ceil(36 * density);
        layer = new SurfaceControl.Builder().setName("aPhone Mirroring Cursor")
                .setBufferSize(2 * half, 2 * half).setFormat(PixelFormat.RGBA_8888).setHidden(true).build();
        tx = new SurfaceControl.Transaction();
        if (display.getLayerStack() != 0) {
            tx.getClass().getMethod("setLayerStack", SurfaceControl.class, int.class).invoke(tx, layer, display.getLayerStack());
        }
        tx.setLayer(layer, 100000);
        surface = new Surface(layer);
    }

    private void render() {
        long now = SystemClock.uptimeMillis();
        float u, v, pulse;
        boolean reset, drag;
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
            drag = !reduced && (remaining > 0 || now - lastDrag < 65);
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
            int sx = width - px < (flipX == 1 ? 34 : 42) * density ? -1 : 1;
            int sy = height - py < (flipY == 1 ? 34 : 42) * density ? -1 : 1;
            boolean animating = pulse < 1 || drag;
            // A regular hover only moves the existing buffer.
            if (!visible || animated || animating || flipX != sx || flipY != sy) {
                flipX = sx;
                flipY = sy;
                draw(pulse, drag && visible ? (previousX - px) / density : 0, drag && visible ? (previousY - py) / density : 0);
            }
            animated = animating;
            if (!visible || px != previousX || py != previousY) {
                tx.setPosition(layer, px - half, py - half).setVisibility(layer, true).apply();
            }
            previousX = px;
            previousY = py;
            visible = true;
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

    private void draw(float pulse, float dx, float dy) {
        Canvas c = surface.lockCanvas(null);
        try {
            c.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR);
            c.translate(half, half);
            c.scale(density, density);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeWidth(3);
            paint.setColor(0xb538ffb2);
            float length = Math.max(1, (float) Math.hypot(dx, dy) / 31);
            if (dx != 0 || dy != 0) {
                c.drawLine(0, 0, dx / length, dy / length, paint);
            }
            if (pulse < 1) {
                paint.setStrokeWidth(2);
                paint.setAlpha((int) (255 * (1 - pulse)));
                c.drawCircle(0, 0, 5 + 20 * pulse, paint);
            }
            float s = 1 - 0.19f * Math.max(0, 1 - Math.abs(pulse - 0.2f) * 4);
            c.scale(s * flipX, s * flipY);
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
        } finally {
            surface.unlockCanvasAndPost(c);
        }
    }

    private void release() {
        visible = false;
        if (surface != null) {
            surface.release();
            surface = null;
        }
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
    }
}
