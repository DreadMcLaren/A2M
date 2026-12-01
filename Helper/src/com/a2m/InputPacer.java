package com.a2m;

import android.os.Looper;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.MotionEvent;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStreamReader;
import java.lang.reflect.Method;
import java.util.LinkedList;
import java.util.ListIterator;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.TreeMap;

/**
 * A2M's touch helper. Runs on the phone (app_process, as the shell user) and injects the Mac's touches
 * at the spacing they were made, rather than the moment they arrive.
 *
 * Some Macs' Wi‑Fi briefly goes quiet a couple of times a second, so touch moves reach the phone in clumps.
 * Injected the moment they land, the content jumps instead of gliding, and Android's fling-speed estimate
 * comes out wrong. Here every touch carries the Mac's own timestamp: the helper learns how unevenly they
 * arrive and replays each one a fixed, small delay after it was made, stamped with its true time — so
 * dragging is as even as on the phone itself and flings get exactly the speed of the gesture.
 *
 * Commands on stdin, one per line (times in microseconds on the Mac's clock):
 *   s TIME                                  clock sync (sent a few times a second)
 *   t TIME ACTION POINTER X Y W H CAP DISP  touch: ACTION 0 down, 1 up, 2 move, 3 cancel; X/Y in a W×H
 *                                           picture of the screen; CAP = most delay (µs) a gesture starting
 *                                           here may use (0 = as soon as it arrives); DISP = display id
 *   w TIME X Y W H HS VS CAP DISP SPREAD    mouse wheel at X/Y: HS/VS scroll amounts (wheel notches, may be
 *                                           fractional); paced like touches (CAP as above); SPREAD = ms to
 *                                           spread it over in small steps (a clicky wheel's notch then
 *                                           glides instead of jumping; 0 = all at once)
 *   c                                       cancel now: drop what's queued and lift every finger
 *   x KEY BASE64 | x KEY -                  set (or clear) a cleanup step: a shell script that puts back
 *                                           something A2M changed on the phone (see below)
 *   q                                       quit normally: A2M puts things back itself
 * End of input without "q" means A2M went away unexpectedly (the link dropped, Wireless debugging was
 * switched off, the Mac app crashed). Then a small watcher, started separately so it outlives this
 * process, runs the cleanup steps on the phone itself — so the phone is never left changed (held
 * rotation, a forced screen, staying unlocked when folded) just because the Mac couldn't say goodbye.
 * Prints "ready" once it can inject, or "error …" and exits.
 */
public final class InputPacer {
    private static final int WINDOW = 256;          // recent arrival samples for clock + jitter estimates
    private static final long MARGIN_NS = 4_000_000; // a little headroom over the measured jitter

    // Arrival samples: (arrival − sent), i.e. clock offset + transit time.
    private final long[] transits = new long[WINDOW];
    private int count, next;

    private final LinkedList<Event> queue = new LinkedList<>(); // in injection order (see queueByTime)
    private final Object lock = new Object();
    private boolean quit;

    // Reader-side gesture state (which schedule the current gesture uses).
    private boolean gestureActive;
    private final java.util.HashSet<Integer> readerPointers = new java.util.HashSet<>(); // fingers down
    private long gestureOffset;   // added to the Mac time to get the phone time to inject at
    // Wheel scrolling is paced on its own schedule: a burst of wheel movement shares one offset.
    private long wheelOffset;
    private long lastWheelSent = Long.MIN_VALUE;
    private static final long WHEEL_BURST_GAP_NS = 300_000_000L; // a pause this long starts a new burst

    // Cleanup steps (reader thread only) and the file the watcher runs if this process ends unexpectedly.
    private final TreeMap<String, String> cleanup = new TreeMap<>();
    private File cleanupFile;

    private Object manager;
    private Method inject;
    private Method setDisplayId;
    private final boolean debug = System.getenv("A2M_DEBUG") != null;

    static final class Event {
        int action, pointer, x, y, w, h, display;
        long at;          // phone time (ns, uptime clock) to inject at
        boolean interrupt;
        boolean wheel;    // a mouse-wheel step (hscroll/vscroll), not a touch
        float hscroll, vscroll;
    }

    public static void main(String[] args) {
        try {
            new InputPacer().run();
        } catch (Throwable t) {
            System.out.println("error " + t);
            System.exit(1);
        }
        System.exit(0);
    }

    private void run() throws Exception {
        try { Looper.prepareMainLooper(); } catch (Throwable ignored) { }
        Class<?> cls;
        try {
            cls = Class.forName("android.hardware.input.InputManagerGlobal"); // Android 14+
        } catch (ClassNotFoundException e) {
            cls = Class.forName("android.hardware.input.InputManager");
        }
        manager = cls.getDeclaredMethod("getInstance").invoke(null);
        inject = manager.getClass().getMethod("injectInputEvent", InputEvent.class, int.class);
        try { setDisplayId = InputEvent.class.getMethod("setDisplayId", int.class); } catch (Throwable ignored) { }

        startWatcher();

        Thread injector = new Thread(this::injectLoop, "a2m-inject");
        injector.setPriority(Thread.MAX_PRIORITY);
        injector.start();
        System.out.println("ready");
        System.out.flush();

        BufferedReader in = new BufferedReader(new InputStreamReader(System.in), 1024);
        String line;
        boolean goodbye = false;
        while ((line = in.readLine()) != null) {
            long arrival = System.nanoTime();
            if (line.isEmpty()) continue;
            char cmd = line.charAt(0);
            if (cmd == 'q') { goodbye = true; break; }
            try {
                if (cmd == 'x') {
                    setCleanup(line);
                } else if (cmd == 'c') {
                    interrupt();
                } else if (cmd == 's') {
                    note(arrival - parseLong(line, 1) * 1000);
                } else if (cmd == 't') {
                    touch(line, arrival);
                } else if (cmd == 'w') {
                    wheel(line, arrival);
                }
            } catch (RuntimeException ignored) {
                // a malformed line: skip it
            }
        }
        // A normal goodbye: A2M puts things back itself, so the watcher stands down.
        if (goodbye && cleanupFile != null) cleanupFile.delete();
        // Leaving (A2M disconnected or went away): never leave a finger pressed on the phone.
        interrupt();
        synchronized (lock) { quit = true; lock.notifyAll(); }
        injector.join(500);
    }

    /**
     * Starts the watcher: a separate shell (its own session, so it survives this process being killed
     * along with the adb connection) that waits for this process to end, then runs the cleanup file if
     * it's still there. A normal goodbye deletes the file first, so then it does nothing.
     */
    private void startWatcher() {
        int pid = android.os.Process.myPid();
        File dir = new File("/data/local/tmp");
        // Files left by watchers that couldn't finish (e.g. the phone restarted): stale, never run them now —
        // A2M has already set up the current session, which they would undo. A file whose helper is still
        // running belongs to another live session of this phone (a phone and a desktop window): keep it.
        File[] old = dir.listFiles((d, name) -> name.startsWith("a2m-cleanup-") && name.endsWith(".sh"));
        if (old != null) for (File f : old) {
            String n = f.getName();
            String owner = n.substring("a2m-cleanup-".length(), n.length() - ".sh".length());
            boolean alive = owner.matches("[0-9]+") && new File("/proc/" + owner).exists();
            if (!alive) f.delete();
        }
        cleanupFile = new File(dir, "a2m-cleanup-" + pid + ".sh");
        String f = cleanupFile.getPath();
        String watch = "while kill -0 " + pid + " 2>/dev/null; do sleep 1; done; "
                + "[ -f " + f + " ] && sh " + f + "; rm -f " + f;
        try {
            Runtime.getRuntime().exec(new String[] {"sh", "-c",
                    "setsid sh -c '" + watch + "' </dev/null >/dev/null 2>&1 &"}).waitFor();
        } catch (Exception e) {
            System.out.println("warn watcher " + e);
        }
    }

    /** "x KEY BASE64" sets a cleanup step, "x KEY -" clears it; the file is rewritten each time. */
    private void setCleanup(String line) {
        String[] f = line.split(" ", 3);
        if (f.length < 3) return;
        if (f[2].equals("-")) cleanup.remove(f[1]);
        else cleanup.put(f[1], new String(Base64.getDecoder().decode(f[2].trim()), java.nio.charset.StandardCharsets.UTF_8));
        if (cleanupFile == null) return;
        if (cleanup.isEmpty()) { cleanupFile.delete(); return; }
        StringBuilder sb = new StringBuilder();
        for (String step : cleanup.values()) sb.append(step).append('\n');
        File tmp = new File(cleanupFile.getPath() + ".tmp");
        try (FileOutputStream out = new FileOutputStream(tmp)) {
            out.write(sb.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
        } catch (Exception e) {
            System.out.println("warn cleanup " + e);
            return;
        }
        // Only the shell user may read or change the steps this phone runs later.
        tmp.setReadable(false, false); tmp.setWritable(false, false); tmp.setExecutable(false, false);
        tmp.setReadable(true, true); tmp.setWritable(true, true);
        if (!tmp.renameTo(cleanupFile)) System.out.println("warn cleanup rename");
    }

    private static long parseLong(String s, int from) {
        return Long.parseLong(s.substring(from).trim());
    }

    private void note(long transit) {
        // A big jump (the Mac slept, or its clock restarted) starts the estimate over.
        if (count > 0 && Math.abs(transit - minTransit()) > 2_000_000_000L) { count = 0; next = 0; }
        transits[next] = transit;
        next = (next + 1) % WINDOW;
        if (count < WINDOW) count++;
    }

    private long minTransit() {
        long m = Long.MAX_VALUE;
        for (int i = 0; i < count; i++) m = Math.min(m, transits[i]);
        return m;
    }

    /** How much later than the fastest recent arrival 99% of arrivals come (ns). */
    private long jitter(long min) {
        if (count < 8) return 0;
        long[] d = new long[count];
        for (int i = 0; i < count; i++) d[i] = transits[i] - min;
        Arrays.sort(d);
        return d[Math.min(count - 1, (int) (count * 0.99))];
    }

    private void touch(String line, long arrival) {
        String[] f = line.split(" ");
        if (f.length < 10) return;
        long sent = Long.parseLong(f[1]) * 1000;
        Event e = new Event();
        e.action = Integer.parseInt(f[2]);
        e.pointer = Integer.parseInt(f[3]);
        e.x = Integer.parseInt(f[4]);
        e.y = Integer.parseInt(f[5]);
        e.w = Integer.parseInt(f[6]);
        e.h = Integer.parseInt(f[7]);
        long cap = Long.parseLong(f[8]) * 1000;
        e.display = Integer.parseInt(f[9]);
        long transit = arrival - sent;
        note(transit);

        if (!gestureActive) {
            if (e.action != 0) return; // stray move/up with no gesture: nothing to do
            long min = minTransit();
            long buffer = cap <= 0 ? 0 : Math.min(cap, jitter(min) + MARGIN_NS);
            // A paced gesture runs a fixed delay behind the Mac, long enough to ride out the link's hiccups.
            // An unpaced one (a click) starts the moment its first touch lands, and keeps that spacing.
            gestureOffset = cap <= 0 ? transit : min + buffer;
            gestureActive = true;
            readerPointers.clear();
        }
        // Only touches for fingers that are down (plus new fingers) go on; anything else is left over
        // from a gesture that was already ended here (an interrupt) and must not start a new one.
        if (e.action == 0) {
            readerPointers.add(e.pointer);
        } else if (e.action == 3) {
            readerPointers.clear();
        } else if (!readerPointers.contains(e.pointer)) {
            if (readerPointers.isEmpty()) gestureActive = false;
            return;
        } else if (e.action == 1) {
            readerPointers.remove(e.pointer);
        }
        if (readerPointers.isEmpty()) gestureActive = false;

        e.at = sent + gestureOffset;
        synchronized (lock) { queue.add(e); lock.notifyAll(); }
    }

    private void wheel(String line, long arrival) {
        String[] f = line.split(" ");
        if (f.length < 11) return;
        long sent = Long.parseLong(f[1]) * 1000;
        int x = Integer.parseInt(f[2]), y = Integer.parseInt(f[3]);
        int w = Integer.parseInt(f[4]), h = Integer.parseInt(f[5]);
        float hs = Float.parseFloat(f[6]), vs = Float.parseFloat(f[7]);
        long cap = Long.parseLong(f[8]) * 1000;
        int disp = Integer.parseInt(f[9]);
        long spread = Math.max(0, Math.min(500, Long.parseLong(f[10]))) * 1_000_000L;
        if (Float.isNaN(hs) || Float.isNaN(vs) || Float.isInfinite(hs) || Float.isInfinite(vs)) return;
        long transit = arrival - sent;
        note(transit);
        // A new burst of wheel movement picks its delay once (like a touch gesture), so the steps within
        // it keep the spacing they were made with.
        if (lastWheelSent == Long.MIN_VALUE || sent - lastWheelSent > WHEEL_BURST_GAP_NS || sent < lastWheelSent) {
            long min = minTransit();
            long buffer = cap <= 0 ? 0 : Math.min(cap, jitter(min) + MARGIN_NS);
            wheelOffset = cap <= 0 ? transit : min + buffer;
        }
        lastWheelSent = sent;
        int steps = spread <= 0 ? 1 : (int) Math.max(1, Math.min(16, spread / 8_000_000L));
        synchronized (lock) {
            for (int i = 0; i < steps; i++) {
                Event e = new Event();
                e.wheel = true;
                e.x = x; e.y = y; e.w = w; e.h = h; e.display = disp;
                e.hscroll = hs / steps;
                e.vscroll = vs / steps;
                e.at = sent + wheelOffset + (steps == 1 ? 0 : i * spread / steps);
                queueByTime(e);
            }
            lock.notifyAll();
        }
    }

    /**
     * Puts a wheel step in its place by time. A quickly spun wheel's notches overlap (each is spread over
     * ~100 ms, and they come faster than that): queued simply in turn, a notch's early steps would wait
     * behind the previous notch's late ones and then go out in a burst. In time order they interleave
     * evenly. (Touches stay in turn: their times only ever increase.) Under the lock.
     */
    private void queueByTime(Event e) {
        ListIterator<Event> it = queue.listIterator(queue.size());
        while (it.hasPrevious()) {
            if (it.previous().at <= e.at) { it.next(); break; }
        }
        it.add(e);
    }

    private void interrupt() {
        gestureActive = false;
        readerPointers.clear();
        Event e = new Event();
        e.interrupt = true;
        synchronized (lock) {
            queue.clear();
            queue.add(e);
            lock.notifyAll();
        }
    }

    // ---- Injection (its own thread) ----

    static final class Pointer {
        int id;
        float x, y;
    }

    private final ArrayList<Pointer> pointers = new ArrayList<>();
    private long downTime, lastTime;
    private int dispW, dispH, display;
    private boolean ignoring; // this gesture doesn't match the screen (e.g. it rotated): drop it

    private void injectLoop() {
        while (true) {
            Event e;
            synchronized (lock) {
                while (queue.isEmpty() && !quit) {
                    try { lock.wait(); } catch (InterruptedException ignored) { }
                }
                if (queue.isEmpty()) return;
                e = queue.peekFirst();
                if (!e.interrupt) {
                    long wait = e.at - System.nanoTime();
                    if (wait > 0 && !quit) {
                        try { lock.wait(wait / 1_000_000, (int) (wait % 1_000_000)); } catch (InterruptedException ignored) { }
                        continue; // something may have changed (an interrupt): look again
                    }
                }
                queue.pollFirst();
            }
            try {
                apply(e);
            } catch (Throwable t) {
                Throwable cause = t.getCause() != null ? t.getCause() : t;
                System.out.println("warn " + cause);
                System.out.flush();
            }
        }
    }

    private void apply(Event e) throws Exception {
        long now = SystemClock.uptimeMillis();
        if (e.wheel) { scroll(e, Math.min(now, e.at / 1_000_000)); return; }
        if (e.interrupt) {
            if (!pointers.isEmpty() && !ignoring) send(MotionEvent.ACTION_CANCEL, Math.max(now, lastTime));
            pointers.clear();
            ignoring = false;
            return;
        }
        // The event's own time (when it was made, on the phone's clock), never before the last one.
        long time = Math.max(lastTime, e.at / 1_000_000);
        if (time > now) time = now;

        if (pointers.isEmpty() && e.action == 0) {
            ignoring = false;
            display = e.display;
            screenSize(e.display);
            if (dispW > 0 && dispH > 0 && (dispW > dispH) != (e.w > e.h)) ignoring = true; // stale orientation
            downTime = time;
        }
        if (pointers.isEmpty() && e.action != 0) return;
        if (ignoring) {
            if (e.action == 0) addPointer(e);
            else if (e.action == 1) removePointer(e.pointer);
            else if (e.action == 3) pointers.clear();
            if (pointers.isEmpty()) ignoring = false;
            return;
        }

        float sx = dispW > 0 && e.w > 0 ? (float) dispW / e.w : 1f;
        float sy = dispH > 0 && e.h > 0 ? (float) dispH / e.h : 1f;
        float x = e.x * sx, y = e.y * sy;
        lastTime = time;

        switch (e.action) {
            case 0: {
                Pointer p = find(e.pointer);
                if (p != null) { p.x = x; p.y = y; send(MotionEvent.ACTION_MOVE, time); break; }
                p = addPointer(e);
                p.x = x; p.y = y;
                int index = pointers.size() - 1;
                send(index == 0 ? MotionEvent.ACTION_DOWN
                        : MotionEvent.ACTION_POINTER_DOWN | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT), time);
                break;
            }
            case 2: {
                Pointer p = find(e.pointer);
                if (p == null) return;
                p.x = x; p.y = y;
                send(MotionEvent.ACTION_MOVE, time);
                break;
            }
            case 1: {
                Pointer p = find(e.pointer);
                if (p == null) return;
                p.x = x; p.y = y;
                int index = pointers.indexOf(p);
                send(pointers.size() == 1 ? MotionEvent.ACTION_UP
                        : MotionEvent.ACTION_POINTER_UP | (index << MotionEvent.ACTION_POINTER_INDEX_SHIFT), time);
                pointers.remove(p);
                break;
            }
            case 3:
                send(MotionEvent.ACTION_CANCEL, time);
                pointers.clear();
                break;
            default:
                break;
        }
    }

    private Pointer find(int id) {
        for (Pointer p : pointers) if (p.id == id) return p;
        return null;
    }

    private Pointer addPointer(Event e) {
        Pointer p = new Pointer();
        p.id = e.pointer;
        pointers.add(p);
        return p;
    }

    private void removePointer(int id) {
        Pointer p = find(id);
        if (p != null) pointers.remove(p);
    }

    private void send(int action, long time) throws Exception {
        int n = pointers.size();
        MotionEvent.PointerProperties[] props = new MotionEvent.PointerProperties[n];
        MotionEvent.PointerCoords[] coords = new MotionEvent.PointerCoords[n];
        int masked = action & MotionEvent.ACTION_MASK;
        for (int i = 0; i < n; i++) {
            Pointer p = pointers.get(i);
            props[i] = new MotionEvent.PointerProperties();
            props[i].id = p.id;
            props[i].toolType = MotionEvent.TOOL_TYPE_FINGER;
            coords[i] = new MotionEvent.PointerCoords();
            coords[i].x = p.x;
            coords[i].y = p.y;
            coords[i].pressure = (masked == MotionEvent.ACTION_UP || masked == MotionEvent.ACTION_CANCEL) ? 0f : 1f;
            coords[i].size = 1f;
        }
        MotionEvent event = MotionEvent.obtain(downTime, time, action, n, props, coords, 0, 0, 1f, 1f, 0, 0,
                InputDevice.SOURCE_TOUCHSCREEN, 0);
        try {
            if (display != 0 && setDisplayId != null) setDisplayId.invoke(event, display);
            inject.invoke(manager, event, 0); // asynchronous, like scrcpy
            if (debug) System.out.println("inj " + masked + " t=" + time + " now=" + SystemClock.uptimeMillis()
                    + " y=" + (n > 0 ? (int) pointers.get(0).y : -1));
        } finally {
            event.recycle();
        }
    }

    // The screen size for wheel steps, looked up at most twice a second (they come many per second).
    private int wheelDisplay = -1, wheelW, wheelH;
    private long wheelSizeAt;

    /** One mouse-wheel step, as a mouse on the phone would send it. */
    private void scroll(Event e, long time) throws Exception {
        if (e.display != wheelDisplay || time - wheelSizeAt > 500) {
            int keepW = dispW, keepH = dispH; // screenSize() writes these; the touch path owns them
            screenSize(e.display);
            wheelW = dispW; wheelH = dispH;
            dispW = keepW; dispH = keepH;
            wheelDisplay = e.display;
            wheelSizeAt = time;
        }
        float sx = wheelW > 0 && e.w > 0 ? (float) wheelW / e.w : 1f;
        float sy = wheelH > 0 && e.h > 0 ? (float) wheelH / e.h : 1f;
        MotionEvent.PointerProperties[] props = { new MotionEvent.PointerProperties() };
        props[0].id = 0;
        props[0].toolType = MotionEvent.TOOL_TYPE_MOUSE;
        MotionEvent.PointerCoords[] coords = { new MotionEvent.PointerCoords() };
        coords[0].x = e.x * sx;
        coords[0].y = e.y * sy;
        coords[0].setAxisValue(MotionEvent.AXIS_HSCROLL, e.hscroll);
        coords[0].setAxisValue(MotionEvent.AXIS_VSCROLL, e.vscroll);
        MotionEvent event = MotionEvent.obtain(time, time, MotionEvent.ACTION_SCROLL, 1, props, coords, 0, 0, 1f, 1f, 0, 0,
                InputDevice.SOURCE_MOUSE, 0);
        try {
            if (e.display != 0 && setDisplayId != null) setDisplayId.invoke(event, e.display);
            inject.invoke(manager, event, 0);
            if (debug) System.out.println("whl v=" + e.vscroll + " t=" + time + " now=" + SystemClock.uptimeMillis());
        } finally {
            event.recycle();
        }
    }

    /** The screen's current size in pixels (in its current orientation), to scale the Mac's coordinates. */
    private void screenSize(int displayId) {
        dispW = 0; dispH = 0;
        try {
            Class<?> dmg = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Object global = dmg.getDeclaredMethod("getInstance").invoke(null);
            Object info = dmg.getMethod("getDisplayInfo", int.class).invoke(global, displayId);
            if (info != null) {
                dispW = info.getClass().getField("logicalWidth").getInt(info);
                dispH = info.getClass().getField("logicalHeight").getInt(info);
            }
        } catch (Throwable ignored) {
            // unknown: use the picture's own coordinates
        }
    }
}
