// A small Debug Adapter Protocol server over JDWP, for Java, Kotlin and Clojure,
// on the JVM or an Android device (after `adb forward tcp:N jdwp:PID`). Run with
// `java JdwpDap.java`; it needs only a JDK and no project model.
//
// Classes are found by the source file they were compiled from. A location counts
// only if it names that file, which matters for Kotlin, where line 82 of a class
// can also be line 82 of a function inlined from somewhere else.

import com.sun.jdi.*;
import com.sun.jdi.connect.AttachingConnector;
import com.sun.jdi.event.*;
import com.sun.jdi.request.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.*;
import java.util.concurrent.*;
import java.util.regex.*;

public class JdwpDap {
    record Breakpoints(String path, String name, String pkg, List<Integer> lines,
            List<EventRequest> requests, Set<Integer> bound, List<Integer> ids) {}
    record Frame(ThreadReference thread, int index) {}

    static VirtualMachine vm;
    static Path root;
    static final Map<String, Breakpoints> breakpoints = new HashMap<>();
    static final Map<String, List<Path>> sources = new HashMap<>();
    static final Map<Integer, Object> handles = new HashMap<>();
    static int sequence, handle, breakpointId;
    // threads running a method for us (see `invoke`), and those of them to let go on
    static final Set<Long> invoking = new HashSet<>(), released = new HashSet<>();
    // nothing of the runtime or the libraries is worth stepping into
    static final String[] SKIP = {"java.*", "javax.*", "jdk.*", "sun.*", "kotlin.*", "kotlinx.*",
        "android.*", "androidx.*", "com.android.*", "dalvik.*", "libcore.*", "clojure.*"};

    public static void main(String[] args) throws Exception {
        InputStream in = new BufferedInputStream(System.in);
        for (;;) {
            Map<?, ?> request = read(in);
            if (request == null) break;
            try {
                handle(request);
            } catch (Exception e) {
                respond(request, false, null, e.getClass().getSimpleName() + ": " + e.getMessage());
            }
        }
        if (vm != null) try { vm.dispose(); } catch (VMDisconnectedException ignored) {}
        System.exit(0);
    }

    static synchronized void handle(Map<?, ?> request) throws Exception {
        String command = (String) request.get("command");
        Map<?, ?> a = request.get("arguments") instanceof Map<?, ?> m ? m : Map.of();
        switch (command) {
            case "initialize" -> respond(request, true, Map.of("supportsConfigurationDoneRequest", true,
                    "supportsEvaluateForHovers", true), null);
            case "attach" -> {
                attach(a);
                respond(request, true, null, null);
                event("initialized", Map.of());
            }
            case "setBreakpoints" -> respond(request, true, Map.of("breakpoints", setBreakpoints(a)), null);
            case "setExceptionBreakpoints", "configurationDone" -> respond(request, true, null, null);
            case "threads" -> {
                List<Object> threads = new ArrayList<>();
                for (ThreadReference t : vm.allThreads()) threads.add(Map.of("id", t.uniqueID(), "name", t.name()));
                respond(request, true, Map.of("threads", threads), null);
            }
            case "stackTrace" -> respond(request, true, stackTrace(thread(a)), null);
            case "scopes" -> respond(request, true, Map.of("scopes", List.of(Map.of("name", "Locals",
                    "variablesReference", a.get("frameId"), "expensive", false))), null);
            case "variables" -> respond(request, true,
                    Map.of("variables", variables(handles.get(number(a, "variablesReference")))), null);
            case "evaluate" -> {
                Frame frame = (Frame) handles.get(number(a, "frameId"));
                Value value = lookup(frame, (String) a.get("expression"));
                Map<String, Object> v = describe(frame.thread(), "", value);
                respond(request, true, Map.of("result", v.get("value"),
                        "variablesReference", v.get("variablesReference")), null);
            }
            case "continue" -> {
                respond(request, true, Map.of("allThreadsContinued", false), null);
                resume(thread(a));
            }
            case "next", "stepIn", "stepOut" -> {
                ThreadReference thread = thread(a);
                respond(request, true, null, null);
                step(thread, command.equals("next") ? StepRequest.STEP_OVER
                        : command.equals("stepIn") ? StepRequest.STEP_INTO : StepRequest.STEP_OUT,
                        thread.frame(0).location());
                resume(thread);
            }
            case "pause" -> {
                ThreadReference thread = thread(a);
                thread.suspend();
                respond(request, true, null, null);
                stopped("pause", thread);
            }
            case "disconnect", "terminate" -> {
                if (vm != null) try { vm.dispose(); } catch (VMDisconnectedException ignored) {}
                vm = null;
                respond(request, true, null, null);
                event("terminated", Map.of());
            }
            default -> respond(request, false, null, "Unsupported: " + command);
        }
    }

    static void attach(Map<?, ?> a) throws Exception {
        root = Path.of((String) a.get("projectRoot"));
        AttachingConnector connector = Bootstrap.virtualMachineManager().attachingConnectors().stream()
                .filter(c -> c.name().equals("com.sun.jdi.SocketAttach")).findFirst().orElseThrow();
        var arguments = connector.defaultArguments();
        arguments.get("hostname").setValue((String) a.get("hostName"));
        arguments.get("port").setValue(String.valueOf(number(a, "port")));
        if (a.get("timeout") != null) arguments.get("timeout").setValue(String.valueOf(number(a, "timeout")));
        vm = connector.attach(arguments);
        Files.walkFileTree(root, new SimpleFileVisitor<Path>() {
            @Override public FileVisitResult preVisitDirectory(Path dir, BasicFileAttributes at) {
                String name = String.valueOf(dir.getFileName());
                return !dir.equals(root) && (name.startsWith(".") || name.equals("build"))
                        ? FileVisitResult.SKIP_SUBTREE : FileVisitResult.CONTINUE;
            }
            @Override public FileVisitResult visitFile(Path file, BasicFileAttributes at) {
                String name = file.getFileName().toString();
                if (name.matches(".*\\.(kt|java|clj|cljc)"))
                    sources.computeIfAbsent(name, k -> new ArrayList<>()).add(file);
                return FileVisitResult.CONTINUE;
            }
        });
        Thread events = new Thread(JdwpDap::events);
        events.setDaemon(true);
        events.start();
    }

    // ---- breakpoints ----

    static String packageOf(Path file) throws IOException {
        String text = Files.readString(file);
        boolean clojure = file.toString().matches(".*\\.cljc?");
        Matcher m = Pattern.compile(clojure ? "(?m)^\\(ns\\s+(?:\\^\\S+\\s+)*([\\w.\\-]+)"
                : "(?m)^\\s*package\\s+([\\w.]+)").matcher(text);
        if (!m.find()) return "";
        String name = m.group(1).replace('-', '_');
        if (!clojure) return name;
        int dot = name.lastIndexOf('.');
        return dot < 0 ? "" : name.substring(0, dot);
    }

    static boolean inPackage(String type, String pkg) {
        int dot = type.lastIndexOf('.');
        return (dot < 0 ? "" : type.substring(0, dot)).equals(pkg);
    }

    static List<Object> setBreakpoints(Map<?, ?> a) throws Exception {
        String path = (String) ((Map<?, ?>) a.get("source")).get("path");
        Breakpoints old = breakpoints.remove(path);
        if (old != null) vm.eventRequestManager().deleteEventRequests(old.requests());
        List<Integer> lines = new ArrayList<>();
        for (Object b : (List<?>) a.get("breakpoints")) lines.add(number((Map<?, ?>) b, "line"));
        List<Object> result = new ArrayList<>();
        if (lines.isEmpty()) return result;
        Path file = Path.of(path);
        Breakpoints wanted = new Breakpoints(path, file.getFileName().toString(), packageOf(file), lines,
                new ArrayList<>(), new HashSet<>(), new ArrayList<>());
        breakpoints.put(path, wanted);
        ClassPrepareRequest prepare = vm.eventRequestManager().createClassPrepareRequest();
        if (!wanted.pkg().isEmpty()) prepare.addClassFilter(wanted.pkg() + ".*");
        prepare.setSuspendPolicy(EventRequest.SUSPEND_EVENT_THREAD);
        prepare.enable();
        wanted.requests().add(prepare);
        for (ReferenceType type : vm.allClasses())
            if (inPackage(type.name(), wanted.pkg())) bind(wanted, type);
        for (int line : lines) {
            wanted.ids().add(++breakpointId);
            result.add(Map.of("id", breakpointId, "line", line, "verified", wanted.bound().contains(line)));
        }
        return result;
    }

    // Set the file's breakpoints wherever `type` has code from those lines
    static void bind(Breakpoints wanted, ReferenceType type) {
        Map<String, Location> first = new LinkedHashMap<>();
        try {
            String stratum = stratum(type);
            for (Location l : type.allLineLocations(stratum, null)) {
                if (!wanted.lines().contains(l.lineNumber(stratum)) || !l.sourceName(stratum).equals(wanted.name()))
                    continue;
                // a Clojure closure's constructor is on the line that makes it
                if (stratum.equals("Java") && (l.method().isConstructor() || l.method().isStaticInitializer()))
                    continue;
                Path found = resolve(l);
                if (found != null && !found.toString().equals(wanted.path())) continue;
                first.putIfAbsent(l.method().name() + l.method().signature() + line(l), l);
            }
        } catch (AbsentInformationException | ClassNotPreparedException ignored) {
            return;
        }
        for (Location l : first.values()) {
            // a class that loads while the breakpoints are being set is found twice
            if (wanted.requests().stream().anyMatch(r -> r instanceof BreakpointRequest b && b.location().equals(l)))
                continue;
            BreakpointRequest request = vm.eventRequestManager().createBreakpointRequest(l);
            request.setSuspendPolicy(EventRequest.SUSPEND_EVENT_THREAD);
            request.enable();
            wanted.requests().add(request);
            wanted.bound().add(line(l));
        }
    }

    // Clojure's compiler writes a source map too, but one that is wrong for the forms
    // a macro generates, so read its classes' line tables as they are ("Java")
    static String stratum(ReferenceType type) {
        try {
            if (type.sourceNames("Java").stream().anyMatch(n -> n.matches(".*\\.cljc?"))) return "Java";
        } catch (AbsentInformationException ignored) {}
        return type.defaultStratum();
    }

    static int line(Location location) {
        return location.lineNumber(stratum(location.declaringType()));
    }

    // The project's file a location was compiled from, or null if it isn't ours
    static Path resolve(Location location) {
        try {
            String stratum = stratum(location.declaringType());
            List<Path> named = sources.getOrDefault(location.sourceName(stratum), List.of());
            String relative = location.sourcePath(stratum).replace('\\', '/');
            for (Path p : named) if (p.toString().endsWith("/" + relative)) return p;
            // Kotlin doesn't require the directory to mirror the package
            return named.size() == 1 && named.get(0).toString().endsWith(".kt") ? named.get(0) : null;
        } catch (AbsentInformationException e) {
            return null;
        }
    }

    // ---- running ----

    static void step(ThreadReference thread, int depth, Location from) {
        clearSteps();
        StepRequest step = vm.eventRequestManager().createStepRequest(thread, StepRequest.STEP_LINE, depth);
        for (String skip : SKIP) step.addClassExclusionFilter(skip);
        step.addCountFilter(1);
        step.setSuspendPolicy(EventRequest.SUSPEND_EVENT_THREAD);
        step.putProperty("from", from);
        step.enable();
    }

    static void clearSteps() {
        vm.eventRequestManager().deleteEventRequests(new ArrayList<>(vm.eventRequestManager().stepRequests()));
    }

    static void resume(ThreadReference thread) {
        handles.clear();
        // a thread still in a toString isn't stopped: it stops when that returns
        if (invoking.contains(thread.uniqueID())) released.add(thread.uniqueID());
        else thread.resume();
    }

    static void events() {
        VirtualMachine watched = vm;
        try {
            for (;;) {
                EventSet set = watched.eventQueue().remove();
                synchronized (JdwpDap.class) {
                    boolean resume = true;
                    for (Event e : set) {
                        // a toString we called runs on past breakpoints in it
                        if (e instanceof LocatableEvent l && invoking.contains(l.thread().uniqueID())) continue;
                        // a step can end on a breakpoint: one stop, not two
                        if (!resume && (e instanceof BreakpointEvent || e instanceof StepEvent)) continue;
                        if (e instanceof ClassPrepareEvent p) {
                            for (Breakpoints b : breakpoints.values()) {
                                if (!inPackage(p.referenceType().name(), b.pkg())) continue;
                                int before = b.bound().size();
                                bind(b, p.referenceType());
                                if (b.bound().size() > before)
                                    for (int i = 0; i < b.lines().size(); i++)
                                        if (b.bound().contains(b.lines().get(i)))
                                            event("breakpoint", Map.of("reason", "changed", "breakpoint",
                                                    Map.of("id", b.ids().get(i), "verified", true)));
                            }
                        } else if (e instanceof BreakpointEvent b) {
                            clearSteps();
                            resume = false;
                            stopped("breakpoint", b.thread());
                        } else if (e instanceof StepEvent s) {
                            Location from = (Location) s.request().getProperty("from");
                            Location at = s.location();
                            resume = false;
                            // step on through code inlined into the method we are in
                            if (at.method().equals(from.method()) && resolve(at) == null) {
                                step(s.thread(), StepRequest.STEP_OVER, from);
                                resume = true;
                            } else {
                                clearSteps();
                                stopped("step", s.thread());
                            }
                        } else if (e instanceof VMDisconnectEvent || e instanceof VMDeathEvent) {
                            event("terminated", Map.of());
                            return;
                        }
                    }
                    if (resume) set.resume();
                }
            }
        } catch (VMDisconnectedException e) {
            event("terminated", Map.of());
        } catch (InterruptedException ignored) {}
    }

    // ---- inspecting ----

    static ThreadReference thread(Map<?, ?> a) {
        long id = ((Number) a.get("threadId")).longValue();
        return vm.allThreads().stream().filter(t -> t.uniqueID() == id).findFirst().orElseThrow();
    }

    static Map<String, Object> stackTrace(ThreadReference thread) throws Exception {
        List<Object> frames = new ArrayList<>();
        int index = 0;
        for (StackFrame f : thread.frames()) {
            Location l = f.location();
            handles.put(++handle, new Frame(thread, index++));
            Map<String, Object> frame = new HashMap<>();
            String type = l.declaringType().name();
            frame.put("id", handle);
            frame.put("name", type.substring(type.lastIndexOf('.') + 1) + "." + l.method().name());
            frame.put("line", Math.max(line(l), 0));
            frame.put("column", 1);
            Path source = resolve(l);
            if (source != null) frame.put("source",
                    Map.of("name", source.getFileName().toString(), "path", source.toString()));
            else frame.put("presentationHint", "subtle");
            frames.add(frame);
        }
        return Map.of("stackFrames", frames, "totalFrames", frames.size());
    }

    // names the compilers make up
    static boolean generated(String name) {
        return name.matches(".*(__\\d+|\\$\\$.*)|\\$i\\$[fa]\\$.*|\\$changed.*|\\$dirty.*|\\$composer.*");
    }

    // The frame's locals, and the fields of `this`, where closures keep what they captured
    static Map<String, Value> locals(Frame frame) throws Exception {
        StackFrame f = frame.thread().frame(frame.index());
        Map<String, Value> result = new LinkedHashMap<>();
        ObjectReference self = f.thisObject();
        if (self != null) {
            // a Clojure fn's `this` is just the fn
            if (!stratum(f.location().declaringType()).equals("Java")) result.put("this", self);
            for (Field field : self.referenceType().fields())
                if (!field.isStatic() && !generated(field.name())) result.put(field.name(), self.getValue(field));
        }
        try {
            List<LocalVariable> visible = f.visibleVariables();
            var values = f.getValues(visible);
            for (LocalVariable v : visible)
                if (!generated(v.name())) result.put(v.name(), values.get(v));
        } catch (AbsentInformationException ignored) {}
        return result;
    }

    static Value lookup(Frame frame, String expression) throws Exception {
        String[] path = expression.trim().split("\\.");
        Map<String, Value> locals = locals(frame);
        if (!locals.containsKey(path[0])) throw new IllegalArgumentException("Only local names and their fields");
        Value value = locals.get(path[0]);
        for (int i = 1; i < path.length; i++) {
            ObjectReference object = (ObjectReference) value;
            value = object.getValue(object.referenceType().fieldByName(path[i]));
        }
        return value;
    }

    static List<Object> variables(Object target) throws Exception {
        List<Object> result = new ArrayList<>();
        if (target instanceof Frame frame) {
            for (var e : locals(frame).entrySet()) result.add(describe(frame.thread(), e.getKey(), e.getValue()));
        } else if (target instanceof Object[] pair) {
            ThreadReference thread = (ThreadReference) pair[0];
            if (pair[1] instanceof ArrayReference array) {
                int i = 0;
                for (Value v : array.length() == 0 ? List.<Value>of() : array.getValues(0, Math.min(array.length(), 100)))
                    result.add(describe(thread, "[" + i++ + "]", v));
            } else if (pair[1] instanceof ObjectReference object) {
                for (Field field : object.referenceType().allFields())
                    if (!field.isStatic()) result.add(describe(thread, field.name(), object.getValue(field)));
            }
        }
        return result;
    }

    static Map<String, Object> describe(ThreadReference thread, String name, Value value) {
        String text;
        String type = value == null ? "null" : value.type().name();
        int reference = 0;
        if (value == null) text = "null";
        else if (value instanceof StringReference s) text = '"' + s.value() + '"';
        else if (value instanceof PrimitiveValue) text = value.toString();
        else {
            ObjectReference object = (ObjectReference) value;
            if (object instanceof ArrayReference array) text = type + " (" + array.length() + ")";
            else text = toString(thread, object);
            handles.put(++handle, new Object[] {thread, object});
            reference = handle;
        }
        if (text.length() > 300) text = text.substring(0, 300) + "…";
        return new HashMap<>(Map.of("name", name, "value", text, "type", type, "variablesReference", reference));
    }

    // What the object says it is: how Clojure and Kotlin data print. A Clojure seq
    // isn't asked: printing one realises all of it, and it may have no end.
    static String toString(ThreadReference thread, ObjectReference object) {
        String type = object.referenceType().name();
        if (!(object.referenceType() instanceof ClassType c)) return type;
        Set<String> is = new HashSet<>();
        for (InterfaceType i : c.allInterfaces()) is.add(i.name());
        if (is.contains("clojure.lang.ISeq") && !is.contains("clojure.lang.IPersistentList")) return type;
        try {
            Method method = c.concreteMethodByName("toString", "()Ljava/lang/String;");
            Callable<Value> print = () -> object.invokeMethod(thread, method, List.of(),
                    ObjectReference.INVOKE_SINGLE_THREADED);
            return ((StringReference) (is.contains("clojure.lang.IPersistentCollection")
                    ? shortened(thread, print) : invoke(thread, print))).value();
        } catch (TimeoutException e) {
            return type + " (" + e.getMessage() + ")";
        } catch (Exception e) {
            return type;
        }
    }

    // A collection may hold a seq without an end, so print only the start of each:
    // set *print-length* (the thread's binding if it has one, as under a REPL) and
    // put it back afterwards.
    static Value shortened(ThreadReference thread, Callable<Value> print) throws Exception {
        ClassType rt = (ClassType) vm.classesByName("clojure.lang.RT").get(0);
        ClassType number = (ClassType) vm.classesByName("java.lang.Long").get(0);
        StringReference ns = vm.mirrorOf("clojure.core"), name = vm.mirrorOf("*print-length*");
        ObjectReference var = (ObjectReference) invoke(thread, () -> rt.invokeMethod(thread,
                rt.concreteMethodByName("var", "(Ljava/lang/String;Ljava/lang/String;)Lclojure/lang/Var;"),
                List.of(ns, name), ClassType.INVOKE_SINGLE_THREADED));
        Value limit = invoke(thread, () -> number.invokeMethod(thread,
                number.concreteMethodByName("valueOf", "(J)Ljava/lang/Long;"),
                List.of(vm.mirrorOf(32L)), ClassType.INVOKE_SINGLE_THREADED));
        ReferenceType vars = var.referenceType();
        ObjectReference binding = (ObjectReference) invoke(thread, () -> var.invokeMethod(thread,
                vars.methodsByName("getThreadBinding").get(0), List.of(), ClassType.INVOKE_SINGLE_THREADED));
        ObjectReference holder = binding != null ? binding : var;
        Field field = holder.referenceType().fieldByName(binding != null ? "val" : "root");
        Value before = holder.getValue(field);
        holder.setValue(field, limit);
        try {
            return invoke(thread, print);
        } finally {
            holder.setValue(field, before);
        }
    }

    // Run a method in a stopped thread. The wait gives up this class's monitor, so that
    // `events` can let the thread past a class it loads or a breakpoint on the way.
    // A method that doesn't return is left running: a debugger can't safely stop it,
    // and the thread can't be asked anything else until it does.
    static Value invoke(ThreadReference thread, Callable<Value> method) throws Exception {
        long id = thread.uniqueID();
        if (!invoking.add(id)) throw new TimeoutException("an earlier toString is still running");
        FutureTask<Value> call = new FutureTask<>(method);
        Thread caller = new Thread(() -> {
            call.run();
            synchronized (JdwpDap.class) {
                invoking.remove(id);
                if (released.remove(id)) try { thread.resume(); } catch (VMDisconnectedException ignored) {}
                JdwpDap.class.notifyAll();
            }
        });
        caller.setDaemon(true);
        caller.start();
        long end = System.nanoTime() + 2_000_000_000L;
        while (invoking.contains(id)) {
            long left = (end - System.nanoTime()) / 1_000_000;
            if (left <= 0) throw new TimeoutException("toString is still running");
            JdwpDap.class.wait(left);
        }
        return call.get();
    }

    // ---- protocol ----

    static int number(Map<?, ?> map, String key) {
        return ((Number) map.get(key)).intValue();
    }

    static void stopped(String reason, ThreadReference thread) {
        event("stopped", Map.of("reason", reason, "threadId", thread.uniqueID()));
    }

    static void respond(Map<?, ?> request, boolean success, Object body, String message) {
        Map<String, Object> m = new HashMap<>(Map.of("type", "response", "request_seq", request.get("seq"),
                "command", request.get("command"), "success", success));
        if (body != null) m.put("body", body);
        if (message != null) m.put("message", message);
        send(m);
    }

    static void event(String name, Object body) {
        send(new HashMap<>(Map.of("type", "event", "event", name, "body", body)));
    }

    static void send(Map<String, Object> message) {
        synchronized (System.out) {
            message.put("seq", ++sequence);
            StringBuilder json = new StringBuilder();
            write(json, message);
            byte[] bytes = json.toString().getBytes(StandardCharsets.UTF_8);
            System.out.print("Content-Length: " + bytes.length + "\r\n\r\n");
            System.out.write(bytes, 0, bytes.length);
            System.out.flush();
        }
    }

    static Map<?, ?> read(InputStream in) throws IOException {
        int length = -1;
        for (;;) {
            StringBuilder line = new StringBuilder();
            int c;
            while ((c = in.read()) != '\n') {
                if (c < 0) return null;
                if (c != '\r') line.append((char) c);
            }
            if (line.length() == 0) break;
            if (line.toString().startsWith("Content-Length:"))
                length = Integer.parseInt(line.substring(15).trim());
        }
        return (Map<?, ?>) parse(new StringReader(new String(in.readNBytes(length), StandardCharsets.UTF_8)));
    }

    static void write(StringBuilder out, Object value) {
        if (value instanceof Map<?, ?> m) {
            out.append('{');
            String separator = "";
            for (var e : m.entrySet()) {
                out.append(separator);
                write(out, e.getKey().toString());
                out.append(':');
                write(out, e.getValue());
                separator = ",";
            }
            out.append('}');
        } else if (value instanceof List<?> list) {
            out.append('[');
            for (int i = 0; i < list.size(); i++) {
                if (i > 0) out.append(',');
                write(out, list.get(i));
            }
            out.append(']');
        } else if (value instanceof String s) {
            out.append('"');
            for (char c : s.toCharArray()) {
                if (c == '"' || c == '\\') out.append('\\').append(c);
                else if (c < 32) out.append(String.format("\\u%04x", (int) c));
                else out.append(c);
            }
            out.append('"');
        } else out.append(value);
    }

    // JSON, as far as a well-behaved client sends it
    static Object parse(StringReader in) throws IOException {
        int c = next(in);
        if (c == '{') {
            Map<String, Object> map = new HashMap<>();
            while ((c = next(in)) != '}') {
                if (c == ',') c = next(in);
                String key = string(in);
                next(in);
                map.put(key, parse(in));
            }
            return map;
        }
        if (c == '[') {
            List<Object> list = new ArrayList<>();
            for (;;) {
                in.mark(1);
                c = next(in);
                if (c == ']') return list;
                if (c != ',') in.reset();
                list.add(parse(in));
            }
        }
        if (c == '"') return string(in);
        StringBuilder word = new StringBuilder().append((char) c);
        for (;;) {
            in.mark(1);
            c = in.read();
            if (c < 0 || ",]} \n\r\t".indexOf(c) >= 0) break;
            word.append((char) c);
        }
        in.reset();
        return switch (word.toString()) {
            case "true" -> true;
            case "false" -> false;
            case "null" -> null;
            default -> Double.valueOf(word.toString()).longValue();
        };
    }

    static int next(StringReader in) throws IOException {
        int c;
        do c = in.read(); while (c == ' ' || c == '\n' || c == '\r' || c == '\t');
        return c;
    }

    static String string(StringReader in) throws IOException {
        StringBuilder s = new StringBuilder();
        int c;
        while ((c = in.read()) != '"') {
            if (c == '\\') {
                c = in.read();
                if (c == 'u') {
                    char[] hex = new char[4];
                    in.read(hex);
                    c = Integer.parseInt(new String(hex), 16);
                } else c = c == 'n' ? '\n' : c == 't' ? '\t' : c == 'r' ? '\r' : c == 'b' ? '\b' : c == 'f' ? '\f' : c;
            }
            s.append((char) c);
        }
        return s.toString();
    }
}
