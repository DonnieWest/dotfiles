// Android Studio's Apply Changes from the command line, with Google's deployer
// (com.android.tools.apkdeployer):
//
//   java -cp <deployer classpath> ApplyChanges.java {install|codeswap|fullswap} --device=SERIAL package apk...
//
// It runs the deployer's own command line class, with two things that class lacks:
// - Its adb library only reads a process's name if asked to beforehand, so it never
//   finds the app and swaps nothing. We ask, and wait for the app's (`device`).
// - That library talks to the adb server through a filter here: it can't read some
//   devices' `track-app` answer (without the feature it asks `track-jdwp`), and it
//   should only ever see the device it was given.

import com.android.adblib.*;
import com.android.adblib.tools.debugging.*;
import com.android.tools.deployer.*;
import com.android.tools.deployer.common.*;
import com.android.utils.StdLogger;
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.function.Supplier;
import java.util.zip.*;

public class ApplyChanges {
    static String serial;

    public static void main(String[] args) throws Exception {
        for (String arg : args)
            if (arg.startsWith("--device=")) serial = arg.substring("--device=".length());
        if (serial == null) throw new IllegalArgumentException("--device=<serial> is required");
        String port = System.getenv("ANDROID_ADB_SERVER_PORT");
        int server = port == null ? 5037 : Integer.parseInt(port);
        ServerSocket filter = new ServerSocket(0, 50, InetAddress.getLoopbackAddress());
        daemon(() -> {
            for (;;) {
                Socket client = filter.accept();
                daemon(() -> serve(client, server));
            }
        });
        System.setProperty("ANDROID_ADB_SERVER_PORT", String.valueOf(filter.getLocalPort()));
        System.exit(deploy(args));
    }

    static int deploy(String[] args) throws Exception {
        var params = DeployRunnerParameters.parse(args);
        // why it failed, in one line for whoever called us
        var logger = new StdLogger(StdLogger.Level.ERROR) {
            @Override public void error(Throwable cause, String format, Object... values) {
                if (cause instanceof DeployerException e)
                    System.out.println("REASON " + (e.getMessage() + " " + Objects.toString(e.getDetails(), ""))
                            .replaceAll("\\s+", " ").strip());
                super.error(cause, format, values);
            }
        };
        // no adb path: the server is ours to use, never to start or stop
        var controller = DeployerRunnerUtilsKt.createAndStartAdbServerControllerBlocking(
                null, DeployerRunnerUtilsKt.getAdbServerPort(logger), StdLogger.Level.ERROR);
        var session = DeployerRunnerUtilsKt.createAdbSession(controller, StdLogger.Level.ERROR);
        ConnectedDevice device = await("No device " + serial, () -> device(session));
        if (!args[0].equals("install"))
            await(params.getApplicationId() + " isn't running", () -> app(device, params.getApplicationId()));
        File databases = new File(System.getProperty("java.io.tmpdir"), "apply-changes-" + System.getProperty("user.name"));
        databases.mkdirs();
        // The deployer only checks files that changed, and would report a native library
        // that came or went as applied, though nothing loads it before an install.
        Path libraries = databases.toPath().resolve("libs-" + serial.replaceAll("\\W", "_") + "-" + params.getApplicationId());
        String now = nativeLibraries(args);
        if (!args[0].equals("install") && Files.exists(libraries) && !Files.readString(libraries).equals(now)) {
            System.out.println("REASON A native library was added or removed.");
            return 1;
        }
        var runner = new DeployerRunner(new DeploymentCacheDatabase(new File(databases, "deploy.db")),
                new SqlApkFileDatabase(new File(databases, "dex.db"), "1"), new UIService() {
                    // The one question it asks is whether to uninstall the app, data and
                    // all, to get the new one on. Never: say so and leave it to the user.
                    public boolean prompt(String question) {
                        System.out.println("NEEDS_UNINSTALL " + question.lines().findFirst().orElse(""));
                        return false;
                    }
                    public void message(String text) { System.out.println(text); }
                });
        var holder = new DeviceHolder(new UnsupportedIDevice(), Optional.of(device), true);
        int code = runner.run(holder, session, args, logger);
        if (code == 0) Files.writeString(libraries, now);
        return code;
    }

    /** The names of the native libraries in the APKs among `args`. */
    static String nativeLibraries(String[] args) throws IOException {
        var names = new TreeSet<String>();
        for (String arg : args)
            if (arg.endsWith(".apk"))
                try (var apk = new ZipFile(arg)) {
                    apk.stream().map(ZipEntry::getName).filter(name -> name.startsWith("lib/")).forEach(names::add);
                }
        return String.join("\n", names);
    }

    static <T> T await(String failure, Supplier<T> look) throws InterruptedException {
        for (int tries = 0; tries < 100; tries++) {
            T found = look.get();
            if (found != null) return found;
            Thread.sleep(100);
        }
        throw new IllegalStateException(failure);
    }

    static ConnectedDevice device(AdbSession session) {
        var devices = AdbSessionKt.getConnectedDevicesTracker(session).getConnectedDevices().getValue();
        for (Object d : (Iterable<?>) devices)
            if (((ConnectedDevice) d).getDeviceInfoFlow().getValue().getSerialNumber().equals(serial)) return (ConnectedDevice) d;
        return null;
    }

    // asking for a process's properties is what starts reading them
    static JdwpProcess app(ConnectedDevice device, String id) {
        var processes = JdwpProcessTrackerKt.getJdwpProcessTracker(device).getProcessesFlow().getValue();
        JdwpProcess found = null;
        for (Object each : (Iterable<?>) processes) {
            var process = (JdwpProcess) each;
            var name = OptionalValueKt.getOrNull(
                    JdwpProcessPropertiesCollectorKt.getProperties(process).getPackageName());
            if (id.equals(name)) found = process;
        }
        return found;
    }

    interface Task { void run() throws Exception; }

    static void daemon(Task task) {
        Thread thread = new Thread(() -> {
            try {
                task.run();
            } catch (Exception closed) {
                // a connection ending
            }
        });
        thread.setDaemon(true);
        thread.start();
    }

    // one connection: requests to the server until one takes over the stream
    static void serve(Socket client, int port) throws Exception {
        try (client; Socket server = new Socket(InetAddress.getLoopbackAddress(), port)) {
            InputStream in = client.getInputStream();
            OutputStream out = server.getOutputStream();
            byte[] request = read(in);
            if (request == null) return;
            String text = new String(request, StandardCharsets.UTF_8);
            if (text.equals("host:kill")) return;
            write(out, request);
            out.flush();
            InputStream reply = server.getInputStream();
            OutputStream back = client.getOutputStream();
            if (text.startsWith("host:track-devices")) {
                status(reply, back);
                for (byte[] list; (list = read(reply)) != null; back.flush())
                    write(back, text.contains("proto") ? onlyProto(list) : onlyLines(list));
            } else if (text.startsWith("host") && text.endsWith(":features")) {
                status(reply, back);
                String features = new String(read(reply), StandardCharsets.UTF_8);
                write(back, String.join(",", Arrays.stream(features.split(","))
                        .filter(f -> !f.equals("track_app")).toList()).getBytes(StandardCharsets.UTF_8));
                back.flush();
            } else {
                daemon(() -> {
                    reply.transferTo(back);
                    client.shutdownOutput();
                });
                in.transferTo(out);
                server.shutdownOutput();
                // until the reply has been passed on
                while (!client.isOutputShutdown() && !client.isClosed()) Thread.sleep(20);
            }
        }
    }

    static void status(InputStream reply, OutputStream back) throws IOException {
        byte[] status = reply.readNBytes(4);
        back.write(status);
        back.flush();
        if (!new String(status, StandardCharsets.US_ASCII).equals("OKAY")) {
            reply.transferTo(back);
            throw new IOException("adb refused");
        }
    }

    // the protocol's unit: four hex digits of length, then that many bytes
    static byte[] read(InputStream in) throws IOException {
        byte[] length = in.readNBytes(4);
        if (length.length < 4) return null;
        return in.readNBytes(Integer.parseInt(new String(length, StandardCharsets.US_ASCII), 16));
    }

    static void write(OutputStream out, byte[] message) throws IOException {
        out.write(String.format("%04x", message.length).getBytes(StandardCharsets.US_ASCII));
        out.write(message);
    }

    static byte[] onlyLines(byte[] list) {
        StringBuilder kept = new StringBuilder();
        for (String line : new String(list, StandardCharsets.UTF_8).split("\n"))
            if (line.startsWith(serial + "\t")) kept.append(line).append('\n');
        return kept.toString().getBytes(StandardCharsets.UTF_8);
    }

    // a protobuf `Devices`: repeated field 1, one device each
    static byte[] onlyProto(byte[] list) {
        ByteArrayOutputStream kept = new ByteArrayOutputStream();
        for (int at = 0; at < list.length; ) {
            int start = at++;
            int length = 0;
            for (int shift = 0; ; shift += 7) {
                byte b = list[at++];
                length |= (b & 0x7f) << shift;
                if (b >= 0) break;
            }
            // the device's own field 1 is its serial
            String device = new String(list, at, length, StandardCharsets.ISO_8859_1);
            at += length;
            if (device.startsWith("\n" + (char) serial.length() + serial)) kept.write(list, start, at - start);
        }
        return kept.toByteArray();
    }
}
