// CamTool: app_process helper（Camera2 + FakeContext，需 android.jar 编译）
// 用法: CLASSPATH=cam-tool.dex app_process / CamTool list
//       CLASSPATH=cam-tool.dex app_process / CamTool front|back <输出jpg>
// 输出: CAM <id> facing=<0前/1后> orientation=<deg>
//       CAM_OK <path> <bytes>   /   CAM_FAIL <原因>
import android.app.ActivityThread;
import android.app.Application;
import android.content.AttributionSource;
import android.content.ContentProviderClient;
import android.content.ContentResolver;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.IContentProvider;
import android.graphics.ImageFormat;
import android.hardware.camera2.*;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.Image;
import android.media.ImageReader;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.Process;
import android.util.Size;
import android.view.Surface;
import java.io.FileOutputStream;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

public class CamTool {
  // app_process 没有真实 Application，相机服务/Settings 查询会因找不到 app 报错；
  // 用 shell 包名的 FakeContext + 空 ContentResolver 绕开（scrcpy 同款思路）。
  static class FakeContentResolver extends ContentResolver {
    FakeContentResolver(Context c) { super(c); }
    protected IContentProvider acquireProvider(Context c, String name) { return null; }
    protected IContentProvider acquireExistingProvider(Context c, String name) { return null; }
    public boolean releaseProvider(IContentProvider p) { return false; }
    public boolean releaseProvider(ContentProviderClient p) { return false; }
  }
  static class FakeContext extends ContextWrapper {
    private final ContentResolver resolver;
    FakeContext(Context base) { super(base); resolver = new FakeContentResolver(this); }
    @Override public String getPackageName() { return "com.android.shell"; }
    @Override public String getOpPackageName() { return "com.android.shell"; }
    @Override public AttributionSource getAttributionSource() {
      return new AttributionSource.Builder(Process.myUid())
          .setPackageName("com.android.shell").build();
    }
    @Override public ContentResolver getContentResolver() { return resolver; }
  }

  static Context initContext() throws Exception {
    try { Looper.prepareMainLooper(); } catch (Exception ignored) {}
    ActivityThread thread = ActivityThread.systemMain();
    Context sys = thread.getSystemContext();
    FakeContext fake = new FakeContext(sys);
    Application app = new Application();
    Method attach = Application.class.getDeclaredMethod("attach", Context.class);
    attach.setAccessible(true);
    attach.invoke(app, fake);
    Field f = ActivityThread.class.getDeclaredField("mInitialApplication");
    f.setAccessible(true);
    f.set(thread, app);
    return fake;
  }

  static String result;
  static CountDownLatch latch;
  static CameraDevice device;
  static CameraCaptureSession session;
  static ImageReader reader;

  static void closeAll() {
    try { if (session != null) session.close(); } catch (Exception ignored) {}
    try { if (device != null) device.close(); } catch (Exception ignored) {}
    try { if (reader != null) reader.close(); } catch (Exception ignored) {}
  }
  static void fail(String msg) {
    if (result == null) result = "CAM_FAIL " + msg;
    closeAll();
    if (latch != null) latch.countDown();
  }

  static int capture(Context ctx, final int wantFacing, final String outPath) throws Exception {
    CameraManager cm = (CameraManager) ctx.getSystemService(Context.CAMERA_SERVICE);
    String camId = null;
    CameraCharacteristics chars = null;
    for (String id : cm.getCameraIdList()) {
      CameraCharacteristics c = cm.getCameraCharacteristics(id);
      Integer facing = c.get(CameraCharacteristics.LENS_FACING);
      if (facing != null && facing == wantFacing) { camId = id; chars = c; break; }
    }
    if (camId == null) { System.out.println("CAM_FAIL no camera facing=" + wantFacing); return 1; }
    Integer sensorOri = chars.get(CameraCharacteristics.SENSOR_ORIENTATION);
    final int ori = sensorOri == null ? 90 : sensorOri;

    StreamConfigurationMap map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
    Size[] sizes = map.getOutputSizes(ImageFormat.JPEG);
    Size best = null; long bestArea = -1;
    for (Size s : sizes) {
      if (s.getWidth() > 1600) continue;
      long area = (long) s.getWidth() * s.getHeight();
      if (area > bestArea) { bestArea = area; best = s; }
    }
    if (best == null) best = sizes[sizes.length - 1];

    HandlerThread ht = new HandlerThread("camtool");
    ht.start();
    final Handler handler = new Handler(ht.getLooper());
    latch = new CountDownLatch(1);
    reader = ImageReader.newInstance(best.getWidth(), best.getHeight(), ImageFormat.JPEG, 2);
    reader.setOnImageAvailableListener(new ImageReader.OnImageAvailableListener() {
      @Override public void onImageAvailable(ImageReader r) {
        Image img = null;
        try {
          img = r.acquireNextImage();
          ByteBuffer buf = img.getPlanes()[0].getBuffer();
          byte[] data = new byte[buf.remaining()];
          buf.get(data);
          FileOutputStream fos = new FileOutputStream(outPath);
          fos.write(data); fos.close();
          result = "CAM_OK " + outPath + " " + data.length;
          closeAll(); latch.countDown();
        } catch (Exception e) {
          fail("write " + e);
        } finally {
          if (img != null) img.close();
        }
      }
    }, handler);

    final Surface surface = reader.getSurface();
    cm.openCamera(camId, new CameraDevice.StateCallback() {
      @Override public void onOpened(CameraDevice d) {
        device = d;
        try {
          d.createCaptureSession(Collections.singletonList(surface),
              new CameraCaptureSession.StateCallback() {
                @Override public void onConfigured(CameraCaptureSession s) {
                  session = s;
                  try {
                    // 先预览一会儿等曝光稳定，再拍
                    CaptureRequest.Builder prev =
                        device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                    prev.addTarget(surface);
                    s.setRepeatingRequest(prev.build(), null, handler);
                    handler.postDelayed(new Runnable() {
                      @Override public void run() {
                        try {
                          CaptureRequest.Builder b =
                              device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE);
                          b.addTarget(surface);
                          b.set(CaptureRequest.JPEG_QUALITY, (byte) 82);
                          b.set(CaptureRequest.CONTROL_AF_MODE,
                              CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);
                          b.set(CaptureRequest.FLASH_MODE, CaptureRequest.FLASH_MODE_OFF);
                          int rot = wantFacing == CameraCharacteristics.LENS_FACING_FRONT
                              ? (360 - ori) % 360 : ori;
                          b.set(CaptureRequest.JPEG_ORIENTATION, rot);
                          s.capture(b.build(), new CameraCaptureSession.CaptureCallback() {
                            @Override public void onCaptureFailed(CameraCaptureSession ss,
                                CaptureRequest req, CaptureFailure failure) {
                              fail("capture reason=" + failure.getReason());
                            }
                          }, handler);
                        } catch (Exception e) { fail("capture " + e); }
                      }
                    }, 900);
                  } catch (Exception e) { fail("preview " + e); }
                }
                @Override public void onConfigureFailed(CameraCaptureSession s) {
                  fail("configure failed");
                }
              }, handler);
        } catch (Exception e) { fail("session " + e); }
      }
      @Override public void onDisconnected(CameraDevice d) { fail("disconnected"); }
      @Override public void onError(CameraDevice d, int error) { fail("device error=" + error); }
    }, handler);

    boolean done = latch.await(20, TimeUnit.SECONDS);
    ht.quitSafely();
    if (!done) { closeAll(); System.out.println("CAM_FAIL timeout"); return 1; }
    System.out.println(result);
    return result != null && result.startsWith("CAM_OK") ? 0 : 1;
  }

  // shrink <in> <out> <maxW>：重编码缩小图（去 EXIF），供 Bark icon 显示
  static int shrink(String in, String out, int maxW) throws Exception {
    BitmapFactory.Options o = new BitmapFactory.Options(); o.inJustDecodeBounds = true;
    BitmapFactory.decodeFile(in, o);
    int sample = 1; while (o.outWidth / (sample * 2) >= maxW) sample *= 2;
    BitmapFactory.Options o2 = new BitmapFactory.Options(); o2.inSampleSize = sample;
    Bitmap b = BitmapFactory.decodeFile(in, o2);
    if (b == null) { System.out.println("CAM_FAIL decode"); return 1; }
    if (b.getWidth() > maxW) {
      int h = Math.max(1, b.getHeight() * maxW / b.getWidth());
      b = Bitmap.createScaledBitmap(b, maxW, h, true);
    }
    FileOutputStream fos = new FileOutputStream(out);
    b.compress(Bitmap.CompressFormat.JPEG, 72, fos); fos.close();
    System.out.println("CAM_OK " + out + " " + new java.io.File(out).length());
    return 0;
  }

  public static void main(String[] args) {
    int rc = 1;
    try {
      Context ctx = initContext();
      if (args.length >= 1 && args[0].equals("list")) {
        CameraManager cm = (CameraManager) ctx.getSystemService(Context.CAMERA_SERVICE);
        for (String id : cm.getCameraIdList()) {
          CameraCharacteristics c = cm.getCameraCharacteristics(id);
          System.out.println("CAM " + id + " facing=" + c.get(CameraCharacteristics.LENS_FACING)
              + " orientation=" + c.get(CameraCharacteristics.SENSOR_ORIENTATION));
        }
        rc = 0;
      } else if (args.length >= 3 && args[0].equals("shrink")) {
        rc = shrink(args[1], args[2], args.length >= 4 ? Integer.parseInt(args[3]) : 720);
      } else if (args.length >= 2 && (args[0].equals("front") || args[0].equals("back"))) {
        int facing = args[0].equals("front")
            ? CameraCharacteristics.LENS_FACING_FRONT
            : CameraCharacteristics.LENS_FACING_BACK;
        rc = capture(ctx, facing, args[1]);
      } else {
        System.out.println("usage: CamTool list | front|back <out.jpg>");
      }
    } catch (Throwable t) {
      System.out.println("CAM_FAIL " + t);
      rc = 1;
    }
    System.exit(rc);
  }
}
