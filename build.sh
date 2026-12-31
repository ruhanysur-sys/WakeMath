#!/usr/bin/env bash
set -e

echo '== Install packages and add Android =='
test -f www/index.html || { echo "www/index.html is missing"; exit 1; }
test -f logo.png || { echo "logo.png is missing"; exit 1; }
npm install
npx cap add android

echo '== Write native alarm code =='
DIR=android/app/src/main/java/com/wakemath/app
mkdir -p "$DIR"
cat > "$DIR/MainActivity.java" <<'JAVA_EOF'
package com.wakemath.app;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.AlarmManager;
import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.PowerManager;
import android.provider.Settings;
import android.util.Base64;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebView;
import com.getcapacitor.BridgeActivity;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.io.FileOutputStream;

public class MainActivity extends BridgeActivity {
    static volatile boolean inFront;
    static MainActivity current;
    private WebView web;
    private boolean pageReady, pinAsked;

    static File soundFile(Context c, String name) {
        return new File(c.getFilesDir(), "tone_" + Integer.toHexString(name.hashCode()));
    }

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        current = this;
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
                | WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 27) {
            try {
                Activity.class.getMethod("setShowWhenLocked", boolean.class).invoke(this, true);
                Activity.class.getMethod("setTurnScreenOn", boolean.class).invoke(this, true);
            } catch (Exception ignored) { }
        }
        web = getBridge().getWebView();
        web.addJavascriptInterface(new Native(), "WakeNative");
        web.reload(); // the page sees WakeNative only after a reload
    }

    @Override protected void onNewIntent(Intent i) { super.onNewIntent(i); deliver(); }

    @Override
    public void onResume() {
        super.onResume();
        inFront = true;
        if (Store.ringing(this) != null) RingService.start(this);
        deliver();
    }

    @Override public void onPause() { inFront = false; super.onPause(); }

    /** While ringing: show over the lock screen, pin the app and push the ring into the page. */
    private void deliver() {
        String json = Store.ringing(this);
        if (json == null) return;
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON | WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD);
        immersive();
        if (pageReady) web.evaluateJavascript("window.__nativeRing&&window.__nativeRing(" + json + ")", null);
        ActivityManager am = (ActivityManager) getSystemService(ACTIVITY_SERVICE);
        if (inFront && !pinAsked && !RingService.inCall(this)
                && am.getLockTaskModeState() == ActivityManager.LOCK_TASK_MODE_NONE) {
            pinAsked = true;
            try { startLockTask(); } catch (Exception ignored) { }
        }
    }

    static void unpinForCall() {
        MainActivity a = current;
        if (a == null || !a.pinAsked) return;
        a.pinAsked = false;
        try { a.stopLockTask(); } catch (Exception ignored) { }
    }

    @Override public void onDestroy() { if (current == this) current = null; super.onDestroy(); }

    private void immersive() {
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_FULLSCREEN);
    }

    private void release() {
        RingService.stop(this);
        pinAsked = false;
        try { stopLockTask(); } catch (Exception ignored) { }
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON | WindowManager.LayoutParams.FLAG_DISMISS_KEYGUARD);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_VISIBLE);
    }

    @Override
    public void onWindowFocusChanged(boolean focus) {
        super.onWindowFocusChanged(focus);
        if (Store.ringing(this) == null) return;
        if (focus) immersive();
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent e) {
        int k = e.getKeyCode();
        if (Store.ringing(this) != null && (k == KeyEvent.KEYCODE_VOLUME_DOWN || k == KeyEvent.KEYCODE_VOLUME_UP
                || k == KeyEvent.KEYCODE_VOLUME_MUTE || k == KeyEvent.KEYCODE_BACK)) return true;
        return super.dispatchKeyEvent(e);
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        if (Store.ringing(this) != null) return; // Back does nothing while the alarm rings
        super.onBackPressed();
    }

    /** Home or Recents pressed during an alarm: bring the math screen back. */
    @Override
    public void onUserLeaveHint() {
        super.onUserLeaveHint();
        if (Store.ringing(this) != null && !RingService.inCall(this)) RingService.start(this);
    }

    private boolean can(Class<?> type, Object target, String method) {
        try { return (Boolean) type.getMethod(method).invoke(target); } catch (Exception e) { return true; }
    }

    private class Native {
        @JavascriptInterface
        public void ready() {
            runOnUiThread(new Runnable() { @Override public void run() { pageReady = true; deliver(); } });
        }

        @JavascriptInterface
        public void ring(String json) {
            if (Store.ringing(MainActivity.this) == null) Store.setRinging(MainActivity.this, json);
            RingService.start(MainActivity.this);
            runOnUiThread(new Runnable() { @Override public void run() { deliver(); } });
        }

        @JavascriptInterface
        public String status() {
            try {
                return new JSONObject()
                        .put("exactAlarm", Build.VERSION.SDK_INT < 31
                                || can(AlarmManager.class, getSystemService(ALARM_SERVICE), "canScheduleExactAlarms"))
                        .put("fullScreen", Build.VERSION.SDK_INT < 34
                                || can(NotificationManager.class, getSystemService(NOTIFICATION_SERVICE), "canUseFullScreenIntent"))
                        .put("overlay", Settings.canDrawOverlays(MainActivity.this)).toString();
            } catch (Exception e) { return "{}"; }
        }

        @JavascriptInterface
        public void openSettings(String type) {
            String action = "exact".equals(type) ? "android.settings.REQUEST_SCHEDULE_EXACT_ALARM"
                    : "fullScreen".equals(type) ? "android.settings.MANAGE_APP_USE_FULL_SCREEN_INTENT"
                    : Settings.ACTION_MANAGE_OVERLAY_PERMISSION;
            try { startActivity(new Intent(action, Uri.parse("package:" + getPackageName()))); } catch (Exception ignored) { }
        }

        @JavascriptInterface
        public void battery() {
            if (((PowerManager) getSystemService(POWER_SERVICE)).isIgnoringBatteryOptimizations(getPackageName())) return;
            try {
                startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:" + getPackageName())));
            } catch (Exception ignored) { }
        }

        @JavascriptInterface
        public void sync(String json) {
            try { Store.replace(MainActivity.this, new JSONArray(json)); } catch (Exception ignored) { }
        }

        @JavascriptInterface public boolean hasSound(String name) { return soundFile(MainActivity.this, name).exists(); }

        @JavascriptInterface
        public void saveSound(String name, String base64) {
            try {
                FileOutputStream out = new FileOutputStream(soundFile(MainActivity.this, name));
                out.write(Base64.decode(base64, Base64.DEFAULT));
                out.close();
            } catch (Exception ignored) { }
        }

        @JavascriptInterface public void timer(String ms, String label) { Store.timer(MainActivity.this, (long) Double.parseDouble(ms), label); }
        @JavascriptInterface public void cancelTimer() { Store.cancelTimer(MainActivity.this); }

        @JavascriptInterface
        public void stopRing() {
            runOnUiThread(new Runnable() { @Override public void run() { release(); } });
        }
    }
}
JAVA_EOF
cat > "$DIR/RingService.java" <<'JAVA_EOF'
package com.wakemath.app;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.res.AssetFileDescriptor;
import android.media.AudioAttributes;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.media.RingtoneManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.PowerManager;
import android.os.Vibrator;
import org.json.JSONObject;
import java.io.File;

/** Plays the alarm at full volume and keeps the math screen in front until it is solved. */
public class RingService extends Service {
    private static final String CHANNEL = "alarm";
    static final String[] BUILT_IN = {"Adhan", "Fajr Adhan", "Fajr Special", "Morning Chime", "Rhythm Pulse", "Warm Melody"};

    private final Handler handler = new Handler();
    private MediaPlayer player;
    private PowerManager.WakeLock wake;
    private int previousVolume = -1;
    private int previousMusic = -1;
    private int ticks;

    static void start(Context c) {
        Intent i = new Intent(c, RingService.class);
        try {
            if (Build.VERSION.SDK_INT >= 26) Context.class.getMethod("startForegroundService", Intent.class).invoke(c, i);
            else c.startService(i);
        } catch (Exception e) { c.startService(i); }
    }

    static void stop(Context c) {
        Store.setRinging(c, null);
        c.stopService(new Intent(c, RingService.class));
    }

    /** True while a phone or internet call is ringing or active, so calls are never blocked. */
    static boolean inCall(Context c) {
        return ((AudioManager) c.getSystemService(Context.AUDIO_SERVICE)).getMode() != AudioManager.MODE_NORMAL;
    }

    @Override public IBinder onBind(Intent i) { return null; }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        startForeground(7, notification());
        String json = Store.ringing(this);
        if (json == null) { stopSelf(); return START_NOT_STICKY; }
        if (wake == null) {
            wake = ((PowerManager) getSystemService(POWER_SERVICE)).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "wakemath:ring");
            wake.acquire();
            AudioManager am = (AudioManager) getSystemService(AUDIO_SERVICE);
            previousVolume = am.getStreamVolume(AudioManager.STREAM_ALARM);
            previousMusic = am.getStreamVolume(AudioManager.STREAM_MUSIC);
            play(json);
            handler.post(guard);
        }
        show();
        return START_STICKY;
    }

    private final Runnable guard = new Runnable() {
        @Override public void run() {
            if (Store.ringing(RingService.this) == null) { stopSelf(); return; }
            boolean call = inCall(RingService.this);
            AudioManager am = (AudioManager) getSystemService(AUDIO_SERVICE);
            try {
                if (call) {
                    if (player != null && player.isPlaying()) player.pause();
                    MainActivity.unpinForCall();
                } else {
                    int max = am.getStreamMaxVolume(AudioManager.STREAM_ALARM);
                    if (am.getStreamVolume(AudioManager.STREAM_ALARM) != max) am.setStreamVolume(AudioManager.STREAM_ALARM, max, 0);
                    int music = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC);
                    if (am.getStreamVolume(AudioManager.STREAM_MUSIC) != music) am.setStreamVolume(AudioManager.STREAM_MUSIC, music, 0);
                    if (player != null && !player.isPlaying()) player.start();
                    if (!MainActivity.inFront && ticks % 3 == 0) show();
                }
            } catch (Exception ignored) { }
            vibrate(!call && ticks % 6 == 0);
            ticks++;
            handler.postDelayed(this, 300);
        }
    };

    private void vibrate(boolean now) {
        if (!now) return;
        try {
            if (new JSONObject(Store.ringing(this)).optBoolean("vibrate", true))
                ((Vibrator) getSystemService(VIBRATOR_SERVICE)).vibrate(900);
        } catch (Exception ignored) { }
    }

    private void play(String json) {
        String name = "Adhan";
        try { name = new JSONObject(json).optString("ringtone", "Adhan"); } catch (Exception ignored) { }
        File custom = MainActivity.soundFile(this, name);
        int slot = -1;
        for (int i = 0; i < BUILT_IN.length; i++) if (BUILT_IN[i].equals(name)) slot = i + 1;
        if (slot < 0 && custom.exists() && open(custom, 0)) return;
        if (open(null, slot < 0 ? 1 : slot)) return;
        try {
            player = create();
            player.setDataSource(this, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM));
            player.prepare();
            player.start();
        } catch (Exception ignored) { }
    }

    private MediaPlayer create() {
        MediaPlayer p = new MediaPlayer();
        p.setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build());
        p.setLooping(true);
        p.setWakeMode(this, PowerManager.PARTIAL_WAKE_LOCK);
        return p;
    }

    private boolean open(File file, int slot) {
        MediaPlayer p = create();
        try {
            if (file != null) p.setDataSource(file.getAbsolutePath());
            else {
                AssetFileDescriptor f = getAssets().openFd("sounds/" + slot + ".mp3");
                p.setDataSource(f.getFileDescriptor(), f.getStartOffset(), f.getLength());
                f.close();
            }
            p.setVolume(1f, 1f);
            p.prepare();
            p.start();
            player = p;
            return true;
        } catch (Exception e) { p.release(); return false; }
    }

    private Intent screen() {
        return new Intent(this, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT | Intent.FLAG_ACTIVITY_SINGLE_TOP);
    }

    private void show() {
        try { startActivity(screen()); } catch (Exception ignored) { }
    }

    private Notification notification() {
        PendingIntent open = PendingIntent.getActivity(this, 2, screen(), PendingIntent.FLAG_UPDATE_CURRENT | Store.IMMUTABLE);
        Notification.Builder b = new Notification.Builder(this)
                .setSmallIcon(R.drawable.ic_stat_wm).setContentTitle("WakeMath alarm")
                .setContentText("Solve 3 math problems to stop").setOngoing(true)
                .setPriority(Notification.PRIORITY_MAX).setCategory(Notification.CATEGORY_ALARM)
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .setContentIntent(open).setFullScreenIntent(open, true);
        if (Build.VERSION.SDK_INT >= 26) {
            try {
                Class<?> type = Class.forName("android.app.NotificationChannel");
                Object channel = type.getConstructor(String.class, CharSequence.class, int.class).newInstance(CHANNEL, "Alarm", 4);
                type.getMethod("setSound", android.net.Uri.class, AudioAttributes.class).invoke(channel, null, null);
                NotificationManager.class.getMethod("createNotificationChannel", type)
                        .invoke(getSystemService(NOTIFICATION_SERVICE), channel);
                Notification.Builder.class.getMethod("setChannelId", String.class).invoke(b, CHANNEL);
            } catch (Exception ignored) { }
        }
        return b.build();
    }

    @Override
    public void onTaskRemoved(Intent root) {
        if (Store.ringing(this) != null) show();
    }

    @Override
    public void onDestroy() {
        handler.removeCallbacks(guard);
        if (player != null) { player.release(); player = null; }
        if (previousVolume >= 0) {
            try { ((AudioManager) getSystemService(AUDIO_SERVICE)).setStreamVolume(AudioManager.STREAM_ALARM, previousVolume, 0); }
            catch (Exception ignored) { }
        }
        if (previousMusic >= 0) {
            try { ((AudioManager) getSystemService(AUDIO_SERVICE)).setStreamVolume(AudioManager.STREAM_MUSIC, previousMusic, 0); }
            catch (Exception ignored) { }
        }
        ((Vibrator) getSystemService(VIBRATOR_SERVICE)).cancel();
        if (wake != null && wake.isHeld()) wake.release();
        wake = null;
        super.onDestroy();
    }
}
JAVA_EOF
cat > "$DIR/AlarmReceiver.java" <<'JAVA_EOF'
package com.wakemath.app;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import org.json.JSONObject;

public class AlarmReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context c, Intent i) {
        if ("com.wakemath.app.FIRE".equals(i.getAction())) {
            JSONObject ring = Store.fire(c, i.getIntExtra("code", 0));
            if (ring == null) return;
            if (Store.ringing(c) == null) Store.setRinging(c, ring.toString());
            RingService.start(c);
        } else {
            Store.scheduleAll(c);
            if (Store.ringing(c) != null) RingService.start(c);
        }
    }
}
JAVA_EOF
cat > "$DIR/Store.java" <<'JAVA_EOF'
package com.wakemath.app;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import org.json.JSONArray;
import org.json.JSONObject;
import java.util.Calendar;

/** Alarm storage and exact scheduling. */
final class Store {
    static final int TIMER_ID = 1;
    static final int IMMUTABLE = 0x04000000;

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("wakemath", Context.MODE_PRIVATE); }

    static JSONArray alarms(Context c) {
        try { return new JSONArray(prefs(c).getString("alarms", "[]")); } catch (Exception e) { return new JSONArray(); }
    }

    private static PendingIntent pending(Context c, int code) {
        Intent i = new Intent(c, AlarmReceiver.class).setAction("com.wakemath.app.FIRE").putExtra("code", code);
        return PendingIntent.getBroadcast(c, code, i, PendingIntent.FLAG_UPDATE_CURRENT | IMMUTABLE);
    }

    static int code(long id) { return (int) (id % 2000000000L) + 10; }

    private static void set(Context c, int code, long at) {
        AlarmManager am = (AlarmManager) c.getSystemService(Context.ALARM_SERVICE);
        PendingIntent show = PendingIntent.getActivity(c, 0, new Intent(c, MainActivity.class), IMMUTABLE);
        try { am.setAlarmClock(new AlarmManager.AlarmClockInfo(at, show), pending(c, code)); }
        catch (SecurityException e) { am.setExact(AlarmManager.RTC_WAKEUP, at, pending(c, code)); }
    }

    private static void cancel(Context c, int code) {
        ((AlarmManager) c.getSystemService(Context.ALARM_SERVICE)).cancel(pending(c, code));
    }

    /** Next time this alarm should ring; days use 0 = Sunday, empty means once. */
    static long next(JSONObject a, long now) {
        String[] t = a.optString("time", "07:00").split(":");
        JSONArray days = a.optJSONArray("days");
        for (int d = 0; d <= 7; d++) {
            Calendar k = Calendar.getInstance();
            k.setTimeInMillis(now);
            k.add(Calendar.DAY_OF_YEAR, d);
            k.set(Calendar.HOUR_OF_DAY, Integer.parseInt(t[0]));
            k.set(Calendar.MINUTE, Integer.parseInt(t[1]));
            k.set(Calendar.SECOND, 0);
            k.set(Calendar.MILLISECOND, 0);
            if (k.getTimeInMillis() <= now) continue;
            if (days == null || days.length() == 0) return k.getTimeInMillis();
            int wd = k.get(Calendar.DAY_OF_WEEK) - 1;
            for (int i = 0; i < days.length(); i++) if (days.optInt(i) == wd) return k.getTimeInMillis();
        }
        return -1;
    }

    static synchronized void replace(Context c, JSONArray list) {
        JSONArray old = alarms(c);
        for (int i = 0; i < old.length(); i++) cancel(c, code(old.optJSONObject(i).optLong("id")));
        prefs(c).edit().putString("alarms", list.toString()).commit();
        scheduleAll(c);
    }

    static synchronized void scheduleAll(Context c) {
        JSONArray list = alarms(c);
        long now = System.currentTimeMillis();
        for (int i = 0; i < list.length(); i++) {
            JSONObject a = list.optJSONObject(i);
            if (!a.optBoolean("enabled")) continue;
            long at = next(a, now);
            if (at > 0) set(c, code(a.optLong("id")), at);
        }
        long timerAt = prefs(c).getLong("timerAt", 0);
        if (timerAt > now) set(c, TIMER_ID, timerAt);
    }

    static void timer(Context c, long ms, String label) {
        long at = System.currentTimeMillis() + ms;
        prefs(c).edit().putLong("timerAt", at).putString("timerLabel", label).commit();
        set(c, TIMER_ID, at);
    }

    static void cancelTimer(Context c) {
        prefs(c).edit().remove("timerAt").commit();
        cancel(c, TIMER_ID);
    }

    /** Called when an alarm fires: returns what to ring and schedules the next one. */
    static synchronized JSONObject fire(Context c, int code) {
        try {
            if (code == TIMER_ID) {
                prefs(c).edit().remove("timerAt").commit();
                return new JSONObject().put("type", "timer").put("label", prefs(c).getString("timerLabel", "Timer"))
                        .put("ringtone", "Morning Chime").put("diff", "easy").put("vibrate", true);
            }
            JSONArray list = alarms(c);
            for (int i = 0; i < list.length(); i++) {
                JSONObject a = list.getJSONObject(i);
                if (code(a.optLong("id")) != code || !a.optBoolean("enabled")) continue;
                JSONArray days = a.optJSONArray("days");
                if (days == null || days.length() == 0) a.put("enabled", false);
                else set(c, code, next(a, System.currentTimeMillis()));
                prefs(c).edit().putString("alarms", list.toString()).commit();
                return new JSONObject().put("type", "alarm").put("id", a.optLong("id")).put("label", a.optString("name", "Alarm"))
                        .put("ringtone", a.optString("ringtone", "Adhan")).put("diff", a.optString("difficulty", "easy"))
                        .put("vibrate", a.optBoolean("vibrate", true)).put("once", days == null || days.length() == 0);
            }
        } catch (Exception ignored) { }
        return null;
    }

    /** The alarm that is ringing now, or null. Survives app restarts and reboots. */
    static String ringing(Context c) { return prefs(c).getString("ringing", null); }
    static void setRinging(Context c, String json) { prefs(c).edit().putString("ringing", json).commit(); }
}
JAVA_EOF

echo '== Sync web files into Android =='
npx cap sync android

echo '== Patch manifest, icons, splash and sounds =='
python3 -m pip install --quiet pillow
python3 - <<'PY_EOF'
import shutil
import base64, os, re
from pathlib import Path
from PIL import Image, ImageDraw

main = Path('android/app/src/main')
res = main / 'res'

# 1. permissions, lock screen flags, alarm service
p = main / 'AndroidManifest.xml'
m = p.read_text()
perms = ['USE_EXACT_ALARM', 'USE_FULL_SCREEN_INTENT', 'SYSTEM_ALERT_WINDOW', 'POST_NOTIFICATIONS',
         'FOREGROUND_SERVICE', 'FOREGROUND_SERVICE_SYSTEM_EXEMPTED', 'WAKE_LOCK', 'VIBRATE',
         'RECEIVE_BOOT_COMPLETED', 'MODIFY_AUDIO_SETTINGS', 'REQUEST_IGNORE_BATTERY_OPTIMIZATIONS']
block = '    <uses-permission android:name="android.permission.SCHEDULE_EXACT_ALARM" android:maxSdkVersion="32" />\n'
block += ''.join(f'    <uses-permission android:name="android.permission.{x}" />\n' for x in perms)
m = m.replace('</manifest>', block + '</manifest>')
m = m.replace('android:allowBackup="true"', 'android:allowBackup="false"\n        android:enableOnBackInvokedCallback="false"')
m = m.replace('android:launchMode="singleTask"',
              'android:launchMode="singleTask"\n            android:screenOrientation="portrait"\n'
              '            android:showWhenLocked="true"\n            android:turnScreenOn="true"')
m = m.replace('    </application>', '''        <service android:name=".RingService" android:exported="false" android:stopWithTask="false"
            android:foregroundServiceType="systemExempted" />
        <receiver android:name=".AlarmReceiver" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED" />
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED" />
                <action android:name="android.intent.action.TIME_SET" />
                <action android:name="android.intent.action.TIMEZONE_CHANGED" />
            </intent-filter>
        </receiver>
    </application>''')
assert '.RingService' in m and 'showWhenLocked' in m and 'USE_EXACT_ALARM' in m
p.write_text(m)

# 2. launcher icons from logo.png
logo = Image.open('logo.png').convert('RGBA')
side = max(logo.size)
square = Image.new('RGBA', (side, side), (0, 0, 0, 0))
square.paste(logo, ((side - logo.width) // 2, (side - logo.height) // 2))
def canvas(size, scale, bg=(0, 0, 0, 0)):
    img = Image.new('RGBA', (size, size), bg)
    inner = round(size * scale)
    icon = square.resize((inner, inner), Image.LANCZOS)
    img.alpha_composite(icon, ((size - inner) // 2, (size - inner) // 2))
    return img
for name, k in {'mdpi': 1, 'hdpi': 1.5, 'xhdpi': 2, 'xxhdpi': 3, 'xxxhdpi': 4}.items():
    d = res / f'mipmap-{name}'
    d.mkdir(exist_ok=True)
    canvas(round(48 * k), 1.0).save(d / 'ic_launcher.png')
    canvas(round(48 * k), 1.0).save(d / 'ic_launcher_round.png')
    canvas(round(108 * k), 0.68).save(d / 'ic_launcher_foreground.png')
(res / 'values/ic_launcher_background.xml').write_text(
    '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n    <color name="ic_launcher_background">#08152D</color>\n</resources>\n')

# small white alarm-clock icon for the status bar
s = Image.new('RGBA', (96, 96), (0, 0, 0, 0))
d = ImageDraw.Draw(s)
white = (255, 255, 255, 255)
d.ellipse((16, 20, 80, 84), outline=white, width=8)
d.line((48, 34, 48, 54, 62, 62), fill=white, width=8, joint='curve')
d.line((10, 24, 26, 10), fill=white, width=9)
d.line((70, 10, 86, 24), fill=white, width=9)
(res / 'drawable').mkdir(exist_ok=True)
s.save(res / 'drawable/ic_stat_wm.png')

# 3. no logo splash: plain white, straight into the app
for f in res.glob('drawable*/splash.png'):
    Image.new('RGB', Image.open(f).size, (255, 255, 255)).save(f)
p = res / 'values/styles.xml'
st = p.read_text()
old = '<item name="android:background">@drawable/splash</item>'
assert old in st
st = st.replace(old, old + '''
        <item name="windowSplashScreenBackground">#FFFFFF</item>
        <item name="windowSplashScreenAnimatedIcon">@android:color/transparent</item>
        <item name="postSplashScreenTheme">@style/AppTheme.NoActionBar</item>''')
st = st.replace('<item name="android:background">@null</item>', '''<item name="android:background">@null</item>
        <item name="android:windowBackground">@color/wm_bg</item>
        <item name="android:statusBarColor">@color/wm_bg</item>
        <item name="android:navigationBarColor">@color/wm_bg</item>''')
p.write_text(st)
(res / 'values/wm_colors.xml').write_text(
    '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n    <color name="wm_bg">#08152D</color>\n</resources>\n')

# 4. copy the six sounds so Android can play them
out = main / 'assets/sounds'
out.mkdir(parents=True, exist_ok=True)
for n in range(1, 7):
    shutil.copyfile(f'www/sounds/{n}.mp3', out / f'{n}.mp3')
print('Android project patched')
PY_EOF

echo '== Build the APK =='
cd android
chmod +x gradlew
./gradlew assembleDebug --no-daemon
cd ..
