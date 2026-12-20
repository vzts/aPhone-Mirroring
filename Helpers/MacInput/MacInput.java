package io.github.vzts.aphone.input;

import android.inputmethodservice.InputMethodService;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.KeyEvent;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.UUID;

/** No UI, network, text queries or persistent data. Only a device-local ADB
 * connection can deliver edits to the currently focused input connection. */
public final class MacInput extends InputMethodService {
    private final Handler main = new Handler(Looper.getMainLooper());
    private final String name = "aphone-" + UUID.randomUUID();
    private final String hello = UUID.randomUUID().toString();
    private volatile LocalServerSocket listener;
    private volatile LocalSocket client;
    private volatile boolean closed;
    private String previous;
    private boolean marking;
    private boolean editing;

    // Only field state crosses back to the Mac. Never read text or send offsets.
    private void editorChanged() {
        marking = false;
        LocalSocket peer = client;
        if (peer == null || closed || previous == null) return;
        try { peer.getOutputStream().write(editing ? 1 : 0); }
        catch (IOException disconnected) { restore(); }
    }

    @Override public void onStartInput(EditorInfo info, boolean restarting) {
        super.onStartInput(info, restarting);
        boolean next = info.inputType != 0;
        if (!restarting || next != editing) {
            editing = next;
            editorChanged();
        }
    }

    @Override public void onFinishInput() {
        super.onFinishInput();
        editing = false;
        editorChanged();
    }

    @Override public void onUpdateSelection(int oldStart, int oldEnd, int start, int end,
                                            int candidatesStart, int candidatesEnd) {
        super.onUpdateSelection(oldStart, oldEnd, start, end, candidatesStart, candidatesEnd);
        if (marking && start != end && (start != oldStart || end != oldEnd)) {
            InputConnection ic = getCurrentInputConnection();
            if (ic != null) ic.finishComposingText();
            editorChanged();
        }
    }

    @Override public boolean onEvaluateInputViewShown() { return false; }
    @Override public boolean onEvaluateFullscreenMode() { return false; }

    @Override public void onCreate() {
        super.onCreate();
        main.postDelayed(() -> { if (client == null) restore(); }, 12000);
        new Thread(this::serve, "MacInput").start();
    }

    @Override protected void dump(FileDescriptor fd, PrintWriter out, String[] args) {
        // The system's DUMP permission guards this diagnostic endpoint.
        for (String arg : args) {
            if ("aphone-v1".equals(arg) && listener != null && client == null && !closed) {
                out.println("APHONE " + name + " " + hello);
            }
        }
    }

    private void serve() {
        try (LocalServerSocket server = new LocalServerSocket(name)) {
            listener = server;
            while (!closed) {
                try (LocalSocket peer = server.accept()) {
                    int uid = peer.getPeerCredentials().getUid();
                    if (uid != 2000 && uid != 0) continue;
                    client = peer;
                    peer.setSoTimeout(10000);
                    peer.getOutputStream().write(hello.getBytes(StandardCharsets.US_ASCII));
                    DataInputStream in = new DataInputStream(peer.getInputStream());
                    while (!closed) {
                        int opcode = in.readUnsignedByte();
                        int n = in.readUnsignedShort();
                        if (n > 16384) return;
                        byte[] bytes = new byte[n];
                        in.readFully(bytes);
                        if (opcode == 0) continue;
                        String value = new String(bytes, StandardCharsets.UTF_8);
                        main.post(() -> apply(opcode, value));
                    }
                }
            }
        } catch (IOException disconnected) {
            // Interrupted or timed out, including abrupt Mac shutdown.
        } finally {
            main.post(this::restore);
        }
    }

    private void restore() {
        if (closed) return;
        closed = true;
        if (previous != null) {
            try { switchInputMethod(previous); return; }
            catch (RuntimeException unavailable) { /* Prior keyboard was removed or disabled. */ }
        }
        if (!switchToPreviousInputMethod()) switchToNextInputMethod(false);
    }

    @Override public void onDestroy() {
        closed = true;
        main.removeCallbacksAndMessages(null);
        try { if (client != null) client.close(); } catch (IOException ignored) {}
        try { if (listener != null) listener.close(); } catch (IOException ignored) {}
        super.onDestroy();
    }

    private void apply(int op, String text) {
        if (closed) return;
        if (op == 1) { previous = text; editorChanged(); return; }
        InputConnection ic = getCurrentInputConnection();
        if (ic == null || !getCurrentInputStarted()) return;
        marking = op == 2;
        switch (op) {
            case 2: ic.setComposingText(text, 1); break;
            case 3: ic.commitText(text, 1); break;
            case 4: ic.finishComposingText(); break;
            case 5:
                ic.finishComposingText();
                ic.performContextMenuAction(android.R.id.selectAll);
                break;
            case 6:
                ic.finishComposingText();
                sendKey(ic, KeyEvent.KEYCODE_DEL);
                break;
            case 7:
                ic.finishComposingText();
                if (!sendDefaultEditorAction(true)) sendKey(ic, KeyEvent.KEYCODE_ENTER);
                break;
        }
    }

    private static void sendKey(InputConnection ic, int code) {
        long t = SystemClock.uptimeMillis();
        ic.sendKeyEvent(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, code, 0));
        ic.sendKeyEvent(new KeyEvent(t, t, KeyEvent.ACTION_UP, code, 0));
    }
}
