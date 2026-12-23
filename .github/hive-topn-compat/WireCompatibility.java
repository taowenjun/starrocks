import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import org.apache.thrift.TBase;
import org.apache.thrift.TSerializer;
import org.apache.thrift.TDeserializer;
import org.apache.thrift.protocol.TBinaryProtocol;
import org.apache.thrift.protocol.TCompactProtocol;
import org.apache.thrift.protocol.TProtocolFactory;

public final class WireCompatibility {
    private static int assertions;
    private static final String NODE = "com.starrocks.thrift.THdfsScanNode";

    private static final class NodeLoader extends URLClassLoader {
        NodeLoader(Path classes) throws Exception {
            super(new URL[] {classes.toUri().toURL()}, WireCompatibility.class.getClassLoader());
        }
        @Override protected synchronized Class<?> loadClass(String name, boolean resolve)
                throws ClassNotFoundException {
            if (name.equals(NODE) || name.startsWith(NODE + "$")) {
                Class<?> c = findLoadedClass(name);
                if (c == null) c = findClass(name);
                if (resolve) resolveClass(c);
                return c;
            }
            return super.loadClass(name, resolve);
        }
    }

    private static void check(boolean condition, String message) {
        assertions++;
        if (!condition) throw new AssertionError(message);
    }

    private static Object call(Object node, String method) throws Exception {
        return node.getClass().getMethod(method).invoke(node);
    }

    private static TBase<?, ?> node(Class<?> type) throws Exception {
        TBase<?, ?> n = (TBase<?, ?>) type.getConstructor().newInstance();
        type.getMethod("setTuple_id", int.class).invoke(n, 42);
        type.getMethod("setTable_name", String.class).invoke(n, "events");
        type.getMethod("setDatabase_name", String.class).invoke(n, "compat_fixture");
        type.getMethod("setHive_column_names", List.class).invoke(n, List.of("dt", "id"));
        return n;
    }

    private static TBase<?, ?> read(byte[] payload, Class<?> type, TProtocolFactory protocol)
            throws Exception {
        TBase<?, ?> n = (TBase<?, ?>) type.getConstructor().newInstance();
        new TDeserializer(protocol).deserialize(n, payload);
        check(call(n, "getTuple_id").equals(42), "tuple id changed");
        check(call(n, "getTable_name").equals("events"), "table name changed");
        check(call(n, "getDatabase_name").equals("compat_fixture"), "late field changed");
        check(call(n, "getHive_column_names").equals(List.of("dt", "id")), "columns changed");
        return n;
    }

    public static void main(String[] args) throws Exception {
        Path root = Path.of(args[0]);
        try (NodeLoader oldLoader = new NodeLoader(root.resolve("old/classes"));
             NodeLoader newLoader = new NodeLoader(root.resolve("new/classes"))) {
            Class<?> oldType = oldLoader.loadClass(NODE);
            Class<?> newType = newLoader.loadClass(NODE);
            check(oldType != newType, "must use independent generated old/new classes");
            check(oldType.getDeclaredField("metaDataMap").get(null) !=
                    newType.getDeclaredField("metaDataMap").get(null), "metadata must differ");
            boolean absent = false;
            try { oldType.getMethod("setHive_partition_topn_limit", long.class); }
            catch (NoSuchMethodException expected) { absent = true; }
            check(absent, "baseline unexpectedly contains field 33");
            int scenarios = 0;
            for (TProtocolFactory protocol : List.of(new TBinaryProtocol.Factory(), new TCompactProtocol.Factory())) {
                TSerializer serializer = new TSerializer(protocol);
                TBase<?, ?> old = node(oldType);
                TBase<?, ?> oldToNew = read(serializer.serialize(old), newType, protocol);
                check(Boolean.FALSE.equals(call(oldToNew, "isSetHive_partition_topn_limit")),
                        "old FE must leave new BE hint unset");
                scenarios++;
                TBase<?, ?> unset = node(newType);
                TBase<?, ?> throughOld = read(serializer.serialize(unset), oldType, protocol);
                TBase<?, ?> unsetBack = read(serializer.serialize(throughOld), newType, protocol);
                check(Boolean.FALSE.equals(call(unsetBack, "isSetHive_partition_topn_limit")),
                        "unset must not become enabled");
                scenarios++;
                for (long limit : new long[] {3, 100, 0, -1, Long.MAX_VALUE}) {
                    TBase<?, ?> current = node(newType);
                    newType.getMethod("setHive_partition_topn_limit", long.class).invoke(current, limit);
                    byte[] payload = serializer.serialize(current);
                    TBase<?, ?> newToOld = read(payload, oldType, protocol);
                    TBase<?, ?> oldBackToNew = read(serializer.serialize(newToOld), newType, protocol);
                    check(Boolean.FALSE.equals(call(oldBackToNew, "isSetHive_partition_topn_limit")),
                            "old receiver must ignore unknown hint");
                    TBase<?, ?> newToNew = read(payload, newType, protocol);
                    check(Boolean.TRUE.equals(call(newToNew, "isSetHive_partition_topn_limit")),
                            "new receiver lost presence");
                    check(call(newToNew, "getHive_partition_topn_limit").equals(limit),
                            "i64 changed on new-to-new wire");
                    scenarios++;
                }
                System.out.println(protocol.getClass().getName() + ": PASS");
            }
            String json = "{\n  \"target_sha\": \"1cbdde0552210d05ccc388ae8a090d0137a71943\",\n"
                    + "  \"baseline_sha\": \"049fbfe04b8573b405188c64874744476dca54b2\",\n"
                    + "  \"scenarios\": " + scenarios + ",\n  \"assertions\": " + assertions + ",\n"
                    + "  \"result\": \"passed\",\n  \"scope\": \"Real old/new generated THdfsScanNode Java code using Binary and Compact Thrift protocols; not a mixed-cluster rollout\"\n}\n";
            Files.writeString(root.resolve("wire-result.json"), json);
            System.out.println(json);
        }
    }
}
