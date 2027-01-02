// LocTool: app_process helper（反射调用框架，无需 android.jar 编译）
// 用法: app_process -cp loc-tool.dex / LocTool loc [timeoutSec]
//       app_process -cp loc-tool.dex / LocTool sms <号码> <正文>
// loc 输出: LOC <provider> <lat> <lon> <hAcc> <ageSec>   （取不到输出 LOC none）
// 重编须 javac -encoding UTF-8 后 d8 同时带 LocTool.class 与 LocTool$1.class，缺内部类发短信会 NoClassDefFound。
// sms 输出: SMS_OK（等 sentIntent 结果码确认发出）/ FAIL <原因>；
// 已提交但回执超时/无回执通道/发送调用抛歧义异常时报 FAIL SMS_UNKNOWN（可能已发出，
// 绝不换 manager 重发，避免重复短信），只有明确未发送才换下一个 manager。
import android.app.Activity;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Handler;
import android.os.HandlerThread;
import java.lang.reflect.*;
import java.util.*;
import java.util.concurrent.*;

public class LocTool {
  static Object ctx() throws Exception {
    Class<?> at = Class.forName("android.app.ActivityThread");
    Object thread = at.getMethod("systemMain").invoke(null);
    return at.getMethod("getSystemContext").invoke(thread);
  }
  static Object svc(Object ctx, String name) throws Exception {
    return ctx.getClass().getMethod("getSystemService", String.class).invoke(ctx, name);
  }
  static void prepareLooper() throws Exception {
    Class<?> looper = Class.forName("android.os.Looper");
    try { looper.getMethod("prepareMainLooper").invoke(null); }
    catch (Exception e) { try { looper.getMethod("prepare").invoke(null); } catch (Exception ignored) {} }
  }

  static int loc(int timeoutSec) throws Exception {
    prepareLooper();
    Object lm = svc(ctx(), "location");
    Class<?> lmCls = Class.forName("android.location.LocationManager");
    // 先看缓存
    List<Object> results = Collections.synchronizedList(new ArrayList<>());
    for (String p : new String[]{"fused", "gps", "network", "passive"}) {
      try {
        Object l = lmCls.getMethod("getLastKnownLocation", String.class).invoke(lm, p);
        if (l != null) results.add(l);
      } catch (Exception ignored) {}
    }
    // 请求新鲜定位（getCurrentLocation，API 30+）
    Class<?> csCls = Class.forName("android.os.CancellationSignal");
    Object cs = csCls.getDeclaredConstructor().newInstance();
    Class<?> consumerCls = Class.forName("java.util.function.Consumer");
    CountDownLatch latch = new CountDownLatch(3);
    Executor exec = r -> new Thread(r).start();
    for (String p : new String[]{"fused", "gps", "network"}) {
      Object consumer = Proxy.newProxyInstance(LocTool.class.getClassLoader(),
          new Class<?>[]{consumerCls}, (proxy, m, a) -> {
            if (m.getName().equals("accept")) {
              if (a != null && a.length > 0 && a[0] != null) results.add(a[0]);
              latch.countDown();
            }
            return null;
          });
      try {
        lmCls.getMethod("getCurrentLocation", String.class, csCls, Executor.class, consumerCls)
            .invoke(lm, p, cs, exec, consumer);
      } catch (Exception e) { latch.countDown(); }
    }
    long deadline = System.currentTimeMillis() + timeoutSec * 1000L;
    while (System.currentTimeMillis() < deadline && latch.getCount() > 0) {
      if (latch.await(250, TimeUnit.MILLISECONDS)) break;
      // 已有新鲜且精度够用的结果就提前返回，不等无回调的 provider 耗满超时
      try {
        Class<?> lc = Class.forName("android.location.Location");
        long now = System.nanoTime();
        synchronized (results) {
          for (Object l : results) {
            double la = (Double) lc.getMethod("getLatitude").invoke(l);
            double lo = (Double) lc.getMethod("getLongitude").invoke(l);
            if ((la == 0.0 && lo == 0.0) || Double.isNaN(la) || Double.isNaN(lo)) continue;
            long age = Math.max(0, (now - (Long) lc.getMethod("getElapsedRealtimeNanos").invoke(l)) / 1000000000L);
            float ac = (Float) lc.getMethod("getAccuracy").invoke(l);
            if (age < 60 && ac > 0 && !Float.isNaN(ac) && ac <= 100) { latch.countDown(); latch.countDown(); latch.countDown(); break; }
          }
        }
      } catch (Exception ignored) {}
    }
    try { csCls.getMethod("cancel").invoke(cs); } catch (Exception ignored) {}
    if (results.isEmpty()) { System.out.println("LOC none"); return 1; }
    // 选：新鲜（age<180s）里精度最好；没有新鲜的选最新一条
    Class<?> locCls = Class.forName("android.location.Location");
    Method mLat = locCls.getMethod("getLatitude"), mLon = locCls.getMethod("getLongitude");
    Method mAcc = locCls.getMethod("getAccuracy"), mProv = locCls.getMethod("getProvider");
    Method mElapsed = locCls.getMethod("getElapsedRealtimeNanos");
    long nowNs = System.nanoTime(); // 与 elapsedRealtime 同源（CLOCK_MONOTONIC）
    Object best = null; double bestScore = 1e18; long bestAge = Long.MAX_VALUE;
    for (Object l : results) {
      double lat = (Double) mLat.invoke(l), lon = (Double) mLon.invoke(l);
      if (lat == 0.0 && lon == 0.0) continue; // 无效坐标（provider unknown 时常见）不选
      if (Double.isNaN(lat) || Double.isNaN(lon)) continue;
      if (lat < -90 || lat > 90 || lon < -180 || lon > 180) continue;
      long age = Math.max(0, (nowNs - (Long) mElapsed.invoke(l)) / 1000000000L);
      float acc = (Float) mAcc.invoke(l);
      if (Float.isNaN(acc) || acc <= 0) acc = 9999f;
      double score = age < 180 ? acc : 100000 + age;
      if (score < bestScore) { bestScore = score; best = l; bestAge = age; }
    }
    if (best == null) { System.out.println("LOC none"); return 1; }
    Object prov = mProv.invoke(best);
    float bAcc = (Float) mAcc.invoke(best);
    System.out.printf(Locale.US, "LOC %s %.6f %.6f %.1f %d%n",
        prov == null ? "unknown" : String.valueOf(prov).replaceAll("[^A-Za-z0-9_-]", "_"), (Double) mLat.invoke(best), (Double) mLon.invoke(best),
        (Float.isNaN(bAcc) || bAcc <= 0) ? 9999f : bAcc, bestAge);
    return 0;
  }

  // app_process 不走 zygote 平台初始化，TelephonyFrameworkInitializer 的
  // TelephonyServiceManager 从未注入，SmsManager 取 ISms 时必 NPE（root/system 都一样）。
  // 发送前手动注入一个，getSmsServiceRegisterer 即可经 ServiceManager 拿到 isms binder。
  static void initTelephony() {
    try {
      Class<?> tfi = Class.forName("android.telephony.TelephonyFrameworkInitializer");
      if (tfi.getMethod("getTelephonyServiceManager").invoke(null) == null) {
        Class<?> tsmCls = Class.forName("android.os.TelephonyServiceManager");
        Object inst = tsmCls.getDeclaredConstructor().newInstance();
        tfi.getMethod("setTelephonyServiceManager", tsmCls).invoke(null, inst);
      }
    } catch (Throwable ignored) {}
  }

  static String smsResultName(int code) {
    switch (code) {
      case Activity.RESULT_OK: return "OK";
      case 1: return "GENERIC_FAILURE";
      case 2: return "RADIO_OFF";
      case 3: return "NULL_PDU";
      case 4: return "NO_SERVICE";
      case 5: return "LIMIT_EXCEEDED";
      case 6: return "FDN_CHECK_FAILURE";
      case 7: return "SHORT_CODE_NOT_ALLOWED";
      case 8: return "SHORT_CODE_NEVER_ALLOWED";
      default: return "code=" + code;
    }
  }

  static HandlerThread smsHandlerThread;
  static int sms(String number, String text) throws Exception {
    prepareLooper();
    initTelephony();
    Class<?> smCls = Class.forName("android.telephony.SmsManager");
    Context c = (Context) ctx();
    List<Object> managers = new ArrayList<>();
    try { Object m = c.getSystemService(smCls); if (m != null) managers.add(m); } catch (Exception ignored) {}
    try {
      Class<?> subCls = Class.forName("android.telephony.SubscriptionManager");
      int subId = (Integer) subCls.getMethod("getDefaultSmsSubscriptionId").invoke(null);
      try { Object m = smCls.getMethod("createForSubscriptionId", int.class).invoke(null, subId); if (m != null) managers.add(m); } catch (Exception ignored) {}
    } catch (Exception ignored) {}
    try { Object m = smCls.getMethod("getDefault").invoke(null); if (m != null) managers.add(m); } catch (Exception ignored) {}
    Throwable last = null;
    for (Object sm : managers) {
      // sentIntent 回执：等系统确认发出才算成功，不再提交即报 OK
      final List<Integer> codes = Collections.synchronizedList(new ArrayList<>());
      BroadcastReceiver receiver = null;
      PendingIntent sentPi = null;
      CountDownLatch latch = null;
      boolean submitted = false; // send* 调用前置 true：此后抛异常可能已入队
      try {
        @SuppressWarnings("unchecked")
        ArrayList<String> parts = (ArrayList<String>) smCls.getMethod("divideMessage", String.class).invoke(sm, text);
        int nParts = (parts == null || parts.isEmpty()) ? 1 : parts.size();
        latch = new CountDownLatch(nParts);
        final CountDownLatch fl = latch;
        String action = "com.surgeforward.SMS_SENT." + android.os.Process.myPid() + "." + System.currentTimeMillis();
        receiver = new BroadcastReceiver() {
          @Override public void onReceive(Context context, Intent intent) {
            codes.add(getResultCode());
            fl.countDown();
          }
        };
        // 回执必须在后台 HandlerThread 上收：主线程被 latch.await 堵住且从未 loop()，
        // 注册在主 looper 上的 receiver 永远派发不到（短信已发出却等满 60 秒超时）。
        HandlerThread ht = new HandlerThread("sms-sent");
        ht.start();
        smsHandlerThread = ht;
        Handler smsHandler = new Handler(ht.getLooper());
        try {
          IntentFilter filter = new IntentFilter(action);
          for (int i = 0; i < nParts; i++) filter.addAction(action + "." + i);
          // NOT_EXPORTED: action 含 pid+时间戳可猜，EXPORTED 时其它 app 可伪造
          // SMS_SENT 回执骗报成功。回执由系统经本进程创建的 PendingIntent 派发，
          // 不需要 exported。注意：dex 尚未按此源码重编（bin 里仍是旧 dex），
          // 重编后须真机验回执仍能收到，短信防重复亦未真机验证。
          c.registerReceiver(receiver, filter, null, smsHandler, Context.RECEIVER_NOT_EXPORTED);
          Intent intent = new Intent(action);
          sentPi = PendingIntent.getBroadcast(c, (int)(System.currentTimeMillis() & 0xffff), intent,
              PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        } catch (Throwable t) {
          sentPi = null; // 回执通道建不起来就退回提交即算，不挡发送
        }
        if (nParts > 1) {
          ArrayList<PendingIntent> sentList = null;
          if (sentPi != null) {
            sentList = new ArrayList<>();
            for (int i = 0; i < nParts; i++) {
              Intent pi = new Intent(action + "." + i);
              // 每段独立 action+requestCode，避免同一 PI 被系统合并只回一次；
              // receiver 只注册一次（同一 filter 含全部 action、同一 handler），
              // 重复注册同一 receiver 且 handler 不同会抛 IllegalState 导致整条不发
              sentList.add(PendingIntent.getBroadcast(c, i + 1, pi,
                  PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
            }
          }
          Method send = smCls.getMethod("sendMultipartTextMessage", String.class, String.class,
              ArrayList.class, ArrayList.class, ArrayList.class);
          submitted = true; // 反射取方法失败仍算未提交，可换 manager
          send.invoke(sm, number, null, parts, sentList, null);
        } else {
          Method send = smCls.getMethod("sendTextMessage", String.class, String.class, String.class,
              PendingIntent.class, PendingIntent.class);
          submitted = true;
          send.invoke(sm, number, null, text, sentPi, null);
        }
        if (sentPi == null) {
          // 无回执通道：已提交但无法确认发出，不报 OK（与回执超时同口径）
          throw new Exception("SMS_UNKNOWN submitted-no-receipt parts=" + nParts);
        }
        boolean done = latch.await(15, TimeUnit.SECONDS);
        if (!done) {
          // 15 秒无（全部）回执：可能已发出也可能没发，报未知不报 OK；
          // 已有明确失败码则报失败。两种情况都不换 manager 重发。
          for (int code : codes) if (code != Activity.RESULT_OK)
            throw new Exception("SMS_FAIL result=" + smsResultName(code) + " parts=" + nParts);
          throw new Exception("SMS_UNKNOWN receipt-timeout parts=" + nParts + " got=" + codes.size());
        }
        for (int code : codes) {
          if (code != Activity.RESULT_OK)
            throw new Exception("SMS_FAIL result=" + smsResultName(code) + " parts=" + nParts);
        }
        if (codes.size() < nParts)
          throw new Exception("SMS_UNKNOWN receipt-incomplete parts=" + nParts + " got=" + codes.size());
        System.out.println("SMS_OK parts=" + nParts);
        return 0;
      } catch (Throwable t) {
        last = t instanceof InvocationTargetException && t.getCause() != null ? t.getCause() : t;
        String msg = String.valueOf(last.getMessage());
        // 已提交且结果已定（失败/未知）：不要换下一个 manager 重发，避免重复短信
        if (msg.startsWith("SMS_FAIL") || msg.startsWith("SMS_UNKNOWN")) break;
        if (submitted) {
          // send* 已调用后抛异常：只有明确在入队前被拒的才算未发送、可换
          // manager（参数校验/无权限/无 ISms 服务）；其余（binder 异常、NPE
          // 等）无法判断是否已入队，同订阅多 manager 重发会重复发短信，
          // 按未知停下。注意：这会放弃旧版靠换 manager 绕过首个 manager
          // 歧义异常的兜底，防重复优先。
          boolean clearlyNotSent = last instanceof IllegalArgumentException
              || last instanceof SecurityException
              || last instanceof IllegalStateException;
          if (!clearlyNotSent) {
            last = new Exception("SMS_UNKNOWN send threw after submit, may have been sent,"
                + " not retrying via another manager: " + last);
            break;
          }
        }
        // 未提交（divideMessage/回执通道准备等阶段失败）或明确未发送：换下一个
      } finally {
        if (receiver != null) try { c.unregisterReceiver(receiver); } catch (Throwable ignored) {}
        if (smsHandlerThread != null) try { smsHandlerThread.quitSafely(); } catch (Throwable ignored) {}
      }
    }
    if (last instanceof Exception) throw (Exception) last;
    throw new Exception("no SmsManager available: " + last);
  }

  static int alarm(int sec, boolean vibrate, boolean flash) throws Exception {
    prepareLooper();
    Object c = ctx();
    // 音量拉满（闹钟流）+ 系统闹钟铃声
    Object am = svc(c, "audio");
    Class<?> amCls = Class.forName("android.media.AudioManager");
    // 铃声实际可能走闹钟/媒体/铃声/通知任一流（MIUI 不一致），全部拉满，结束恢复原值
    String[] streamNames = {"STREAM_ALARM", "STREAM_MUSIC", "STREAM_RING", "STREAM_NOTIFICATION"};
    int[] streams = new int[streamNames.length]; int[] savedVol = new int[streamNames.length];
    int savedRinger = -1;
    try { savedRinger = (Integer) amCls.getMethod("getRingerMode").invoke(am);
      amCls.getMethod("setRingerMode", int.class).invoke(am, amCls.getField("RINGER_MODE_NORMAL").getInt(null));
    } catch (Exception ignored) {}
    for (int i = 0; i < streamNames.length; i++) {
      try { streams[i] = amCls.getField(streamNames[i]).getInt(null);
        savedVol[i] = (Integer) amCls.getMethod("getStreamVolume", int.class).invoke(am, streams[i]);
        int mx = (Integer) amCls.getMethod("getStreamMaxVolume", int.class).invoke(am, streams[i]);
        amCls.getMethod("setStreamVolume", int.class, int.class, int.class).invoke(am, streams[i], mx, 0);
      } catch (Exception ignored) { streams[i] = -1; }
    }
    Class<?> rmCls = Class.forName("android.media.RingtoneManager");
    Object uri = rmCls.getMethod("getDefaultUri", int.class).invoke(null, rmCls.getField("TYPE_ALARM").getInt(null));
    Object ring = rmCls.getMethod("getRingtone", Class.forName("android.content.Context"), Class.forName("android.net.Uri")).invoke(null, c, uri);
    if (ring != null) {
      try { Class<?> aaCls = Class.forName("android.media.AudioAttributes");
        Object aa = aaCls.getMethod("build").invoke(aaCls.getDeclaredConstructor().newInstance());
        // 上面空构造可能不存在，走 Builder
        ring.getClass().getMethod("setAudioAttributes", aaCls).invoke(ring, aa);
      } catch (Exception ignored) {
        try { Class<?> bCls = Class.forName("android.media.AudioAttributes$Builder");
          Object b = bCls.getDeclaredConstructor().newInstance();
          Class<?> aaCls = Class.forName("android.media.AudioAttributes");
          bCls.getMethod("setUsage", int.class).invoke(b, aaCls.getField("USAGE_ALARM").getInt(null));
          bCls.getMethod("setContentType", int.class).invoke(b, aaCls.getField("CONTENT_TYPE_SONIFICATION").getInt(null));
          Object aa = bCls.getMethod("build").invoke(b);
          ring.getClass().getMethod("setAudioAttributes", aaCls).invoke(ring, aa);
        } catch (Exception ignored2) {}
      }
      try { ring.getClass().getMethod("setVolume", float.class).invoke(ring, 1.0f); } catch (Exception ignored) {}
      ring.getClass().getMethod("play").invoke(ring);
    }
    Object vib = null;
    if (vibrate) {
      try {
        vib = svc(c, "vibrator");
        Class<?> veCls = Class.forName("android.os.VibrationEffect");
        Object eff = veCls.getMethod("createWaveform", long[].class, int.class)
            .invoke(null, new long[]{0, 600, 300, 600, 300}, 0);
        vib.getClass().getMethod("vibrate", veCls).invoke(vib, eff);
      } catch (Exception ignored) {}
    }
    // 闪光手动勾选：勾了白天晚上都闪，不自动判昼夜
    Object cam = null; String camId = null;
    if (flash) { try { cam = svc(c, "camera");
      String[] ids = (String[]) cam.getClass().getMethod("getCameraIdList").invoke(cam);
      if (ids.length > 0) camId = ids[0]; } catch (Exception ignored) {} }
    long end = System.currentTimeMillis() + sec * 1000L; boolean on = false;
    while (System.currentTimeMillis() < end) {
      if (cam != null && camId != null) { on = !on;
        try { cam.getClass().getMethod("setTorchMode", String.class, boolean.class).invoke(cam, camId, on); }
        catch (Exception ignored) {} }
      Thread.sleep(450);
    }
    if (cam != null && camId != null) try {
      cam.getClass().getMethod("setTorchMode", String.class, boolean.class).invoke(cam, camId, false); } catch (Exception ignored) {}
    if (ring != null) try { ring.getClass().getMethod("stop").invoke(ring); } catch (Exception ignored) {}
    if (vib != null) try { vib.getClass().getMethod("cancel").invoke(vib); } catch (Exception ignored) {}
    for (int i = 0; i < streams.length; i++) if (streams[i] >= 0) {
      try { amCls.getMethod("setStreamVolume", int.class, int.class, int.class).invoke(am, streams[i], savedVol[i], 0); }
      catch (Exception ignored) {}
    }
    if (savedRinger >= 0) try { amCls.getMethod("setRingerMode", int.class).invoke(am, savedRinger); } catch (Exception ignored) {}
    System.out.println("ALARM_OK flash=" + flash);
    return 0;
  }

  // vib：只振动不响铃（振动子功能独立于警报）
  static int vib() throws Exception {
    prepareLooper();
    Object vib = svc(ctx(), "vibrator");
    Class<?> veCls = Class.forName("android.os.VibrationEffect");
    Object eff = veCls.getMethod("createWaveform", long[].class, int.class)
        .invoke(null, new long[]{0, 600, 300, 600, 300, 600}, -1);
    vib.getClass().getMethod("vibrate", veCls).invoke(vib, eff);
    Thread.sleep(2400);
    System.out.println("VIB_OK");
    return 0;
  }

  // exif <in> <out> <epochSec>（坐标经环境变量 EXIF_LAT/EXIF_LNG 传入，不进进程参数，空=无坐标）：给 JPEG 写 EXIF（DateTime/DateTimeOriginal，
  // 有坐标时另写 GPS 经纬度与 UTC 时间戳），已有 Exif APP1 先剔除再写入，其余字节原样保留。
  // shrink 重编码会丢 EXIF，调用方 shrink 后用本命令把定位/时间写回，照片信息不丢。
  static void put16(java.io.ByteArrayOutputStream o, int v) { o.write(v & 0xff); o.write((v >> 8) & 0xff); }
  static void put32(java.io.ByteArrayOutputStream o, long v) {
    o.write((int) (v & 0xff)); o.write((int) ((v >> 8) & 0xff));
    o.write((int) ((v >> 16) & 0xff)); o.write((int) ((v >> 24) & 0xff));
  }
  static void entry(java.io.ByteArrayOutputStream o, int tag, int type, long count, long valOff) {
    put16(o, tag); put16(o, type); put32(o, count); put32(o, valOff);
  }
  static void rational(java.io.ByteArrayOutputStream o, long num, long den) { put32(o, num); put32(o, den); }
  static void dms(java.io.ByteArrayOutputStream o, double v) {
    v = Math.abs(v); long d = (long) v; double rem = (v - d) * 60; long m = (long) rem;
    long s = Math.round((rem - m) * 60 * 10000);
    if (s >= 600000) { s -= 600000; m++; } if (m >= 60) { m -= 60; d++; }
    rational(o, d, 1); rational(o, m, 1); rational(o, s, 10000);
  }
  static int exif(String in, String out, String latS, String lngS, long epoch) throws Exception {
    byte[] jpg = java.nio.file.Files.readAllBytes(new java.io.File(in).toPath());
    if (jpg.length < 4 || (jpg[0] & 0xff) != 0xff || (jpg[1] & 0xff) != 0xd8) {
      System.out.println("EXIF_FAIL not jpeg"); return 1;
    }
    boolean gps = latS != null && !latS.isEmpty() && lngS != null && !lngS.isEmpty();
    double lat = gps ? Double.parseDouble(latS) : 0, lng = gps ? Double.parseDouble(lngS) : 0;
    java.text.SimpleDateFormat local = new java.text.SimpleDateFormat("yyyy:MM:dd HH:mm:ss");
    String dt = local.format(new java.util.Date(epoch * 1000L)) + "\0"; // 20 字节含结尾 0
    java.text.SimpleDateFormat utcD = new java.text.SimpleDateFormat("yyyy:MM:dd");
    utcD.setTimeZone(java.util.TimeZone.getTimeZone("UTC"));
    java.util.Calendar utc = java.util.Calendar.getInstance(java.util.TimeZone.getTimeZone("UTC"));
    utc.setTimeInMillis(epoch * 1000L);
    String gpsDate = utcD.format(new java.util.Date(epoch * 1000L)) + "\0"; // 11 字节
    // TIFF 布局：头 8 + IFD0 + ExifIFD(30) + GPSIFD(90) + 数据区
    int n0 = gps ? 3 : 2;
    int ifd0Off = 8, ifd0Size = 2 + n0 * 12 + 4;
    int exifOff = ifd0Off + ifd0Size, exifSize = 2 + 2 * 12 + 4;
    int gpsOff = exifOff + exifSize, gpsSize = gps ? 2 + 7 * 12 + 4 : 0;
    int dataOff = gpsOff + gpsSize;
    int dtOff = dataOff, dtoOff = dtOff + 20, dtdOff = dtoOff + 20;
    int latOff = dtdOff + 20, lngOff = latOff + 24, gtsOff = lngOff + 24, gdateOff = gtsOff + 24;
    java.io.ByteArrayOutputStream t = new java.io.ByteArrayOutputStream();
    t.write('I'); t.write('I'); put16(t, 42); put32(t, ifd0Off);
    put16(t, n0);
    entry(t, 0x0132, 2, 20, dtOff);            // DateTime
    entry(t, 0x8769, 4, 1, exifOff);           // ExifIFD 指针
    if (gps) entry(t, 0x8825, 4, 1, gpsOff);   // GPSIFD 指针
    put32(t, 0);
    put16(t, 2);
    entry(t, 0x9003, 2, 20, dtoOff);           // DateTimeOriginal
    entry(t, 0x9004, 2, 20, dtdOff);           // DateTimeDigitized
    put32(t, 0);
    if (gps) {
      put16(t, 7);
      entry(t, 0x0000, 1, 4, 0x00000302L);     // GPSVersionID 2.3.0.0（小端内联）
      entry(t, 0x0001, 2, 2, lat >= 0 ? 'N' : 'S'); // GPSLatitudeRef 内联
      entry(t, 0x0002, 5, 3, latOff);          // GPSLatitude
      entry(t, 0x0003, 2, 2, lng >= 0 ? 'E' : 'W'); // GPSLongitudeRef 内联
      entry(t, 0x0004, 5, 3, lngOff);          // GPSLongitude
      entry(t, 0x0007, 5, 3, gtsOff);          // GPSTimeStamp（UTC）
      entry(t, 0x001D, 2, 11, gdateOff);       // GPSDateStamp（UTC）
      put32(t, 0);
    }
    t.write(dt.getBytes("US-ASCII")); t.write(dt.getBytes("US-ASCII")); t.write(dt.getBytes("US-ASCII"));
    if (gps) {
      dms(t, lat); dms(t, lng);
      rational(t, utc.get(java.util.Calendar.HOUR_OF_DAY), 1);
      rational(t, utc.get(java.util.Calendar.MINUTE), 1);
      rational(t, utc.get(java.util.Calendar.SECOND), 1);
      t.write(gpsDate.getBytes("US-ASCII"));
      if ((t.size() & 1) == 1) t.write(0);
    }
    byte[] tiff = t.toByteArray();
    int segLen = 2 + 6 + tiff.length;
    java.io.ByteArrayOutputStream o = new java.io.ByteArrayOutputStream();
    o.write(0xff); o.write(0xd8);
    o.write(0xff); o.write(0xe1); o.write((segLen >> 8) & 0xff); o.write(segLen & 0xff);
    o.write("Exif\0\0".getBytes("US-ASCII")); o.write(tiff);
    // 原图其余部分照抄，仅剔除已有 Exif APP1（SOS 之后是扫描数据，整段照抄）
    int i = 2;
    while (i + 4 <= jpg.length) {
      if ((jpg[i] & 0xff) != 0xff) break;
      int marker = jpg[i + 1] & 0xff;
      if (marker == 0xda || marker == 0xd9) break; // SOS/EOI
      if (marker >= 0xd0 && marker <= 0xd7 || marker == 0x01) { o.write(jpg, i, 2); i += 2; continue; }
      int len = ((jpg[i + 2] & 0xff) << 8) | (jpg[i + 3] & 0xff);
      if (len < 2 || i + 2 + len > jpg.length) break;
      boolean oldExif = marker == 0xe1 && len >= 8
          && jpg[i + 4] == 'E' && jpg[i + 5] == 'x' && jpg[i + 6] == 'i' && jpg[i + 7] == 'f'
          && jpg[i + 8] == 0 && jpg[i + 9] == 0;
      if (!oldExif) o.write(jpg, i, 2 + len);
      i += 2 + len;
    }
    o.write(jpg, i, jpg.length - i);
    java.nio.file.Files.write(new java.io.File(out).toPath(), o.toByteArray());
    System.out.println("EXIF_OK " + out + " gps=" + (gps ? 1 : 0));
    return 0;
  }

  // shrink <in> <out> <maxW>：反射 BitmapFactory 重编码缩小（重编码丢 EXIF，调用方随后 exif 写回）
  static int shrink(String in, String out, int maxW) throws Exception {
    Class<?> bf = Class.forName("android.graphics.BitmapFactory");
    Class<?> optCls = Class.forName("android.graphics.BitmapFactory$Options");
    Object o = optCls.getDeclaredConstructor().newInstance();
    optCls.getField("inJustDecodeBounds").setBoolean(o, true);
    bf.getMethod("decodeFile", String.class, optCls).invoke(null, in, o);
    int w = optCls.getField("outWidth").getInt(o);
    int sample = 1; while (w / (sample * 2) >= maxW) sample *= 2;
    Object o2 = optCls.getDeclaredConstructor().newInstance();
    optCls.getField("inSampleSize").setInt(o2, sample);
    Object bmp = bf.getMethod("decodeFile", String.class, optCls).invoke(null, in, o2);
    if (bmp == null) { System.out.println("CAM_FAIL decode"); return 1; }
    Class<?> bmpCls = Class.forName("android.graphics.Bitmap");
    int bw = (Integer) bmpCls.getMethod("getWidth").invoke(bmp);
    int bh = (Integer) bmpCls.getMethod("getHeight").invoke(bmp);
    if (bw > maxW) bmp = bmpCls.getMethod("createScaledBitmap", bmpCls, int.class, int.class, boolean.class)
        .invoke(null, bmp, maxW, Math.max(1, bh * maxW / bw), true);
    Class<?> fmtCls = Class.forName("android.graphics.Bitmap$CompressFormat");
    Object jpeg = fmtCls.getField("JPEG").get(null);
    java.io.FileOutputStream fos = new java.io.FileOutputStream(out);
    bmpCls.getMethod("compress", fmtCls, int.class, java.io.OutputStream.class).invoke(bmp, jpeg, 72, fos);
    fos.close();
    System.out.println("CAM_OK " + out + " " + new java.io.File(out).length());
    return 0;
  }

  // 锁屏密码错误次数（自上次成功解锁以来）：DevicePolicyManager 系统接口，
  // 须以 system 身份调用（普通应用无权限）。输出 FAILED <n>。
  static int failedAttempts() throws Exception {
    prepareLooper();
    Object dpm = svc(ctx(), "device_policy");
    Object n = dpm.getClass().getMethod("getCurrentFailedPasswordAttempts", int.class)
        .invoke(dpm, 0);
    System.out.println("FAILED " + n);
    return 0;
  }

  public static void main(String[] args) {
    int rc = 1;
    try {
      if (args.length >= 1 && args[0].equals("loc")) {
        rc = loc(args.length >= 2 ? Integer.parseInt(args[1]) : 45);
      } else if (args.length >= 3 && args[0].equals("shrink")) {
        rc = shrink(args[1], args[2], args.length >= 4 ? Integer.parseInt(args[3]) : 720);
      } else if (args.length >= 1 && args[0].equals("vib")) {
        rc = vib();
      } else if (args.length >= 4 && args[0].equals("exif")) {
        rc = exif(args[1], args[2], System.getenv("EXIF_LAT"), System.getenv("EXIF_LNG"),
            Long.parseLong(args[3]));
      } else if (args.length >= 1 && args[0].equals("alarm")) {
        rc = alarm(args.length >= 2 ? Integer.parseInt(args[1]) : 30,
                   args.length < 3 || !args[2].equals("novib"),
                   args.length >= 4 && args[3].equals("flash"));
      } else if (args.length >= 1 && args[0].equals("failed")) {
        rc = failedAttempts();
      } else if (args.length >= 3 && args[0].equals("sms")) {
        StringBuilder sb = new StringBuilder();
        for (int i = 2; i < args.length; i++) { if (i > 2) sb.append(' '); sb.append(args[i]); }
        rc = sms(args[1], sb.toString());
      } else {
        System.out.println("usage: LocTool loc [sec] | sms <number> <text>");
      }
    } catch (Throwable t) {
      Throwable c = t instanceof InvocationTargetException && t.getCause() != null ? t.getCause() : t;
      System.out.println("FAIL " + c);
      rc = 1;
    }
    System.exit(rc);
  }
}
