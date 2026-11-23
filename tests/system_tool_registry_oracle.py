"""Check generated system tools and the SystemTools panel against Java and PostgreSQL.

Usage: python tests/system_tool_registry_oracle.py <original-z8-root> [postgres-bin-directory]
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from postgres_support import postgres_bin, temporary_postgres
from runtime_support import import_args, runtime_library

ROOT = Path(__file__).resolve().parents[1]
COMPILER = ROOT / ("z8d.exe" if os.name == "nt" else "z8d")
BL_ROOT = ROOT / "vendor/z8/org.zenframework.z8.lang/src/bl"
SERVER = Path("org.zenframework.z8.server")
JAVA_ROOT = SERVER / "src/main/java/org/zenframework/z8/server"
PINNED = "777acbd3b32a94b4cd09b44ba313492189ef3fd8"
TOOLS = {
    "BaseTool": ("Query", "7"),
    "DerivedTool": ("BaseTool", None),
    "EarlyTool": ("Query", "-10"),
    "EqualTool": ("Query", "7"),
    "LateTool": ("Query", "1200"),
    "MalformedTool": ("Query", "invalid"),
    "OverflowTool": ("Query", "2147483648"),
    "SiblingTool": ("BaseTool", "7"),
    "UnmarkedTool": ("Query", None),
}


def java_panel(original, temp):
    jars = sorted((original / SERVER / "target/libs").glob("*.jar"))
    if not jars:
        raise SystemExit("Original server JAR not found")
    cache = Path.home() / ".gradle/caches/modules-2/files-2.1"
    for dependency in ("org.zenframework.z8.dependencies.commons", "commons-logging/commons-logging"):
        jars.extend(jar for jar in (cache / dependency).rglob("*.jar") if not jar.name.endswith("-sources.jar"))
    classpath = os.pathsep.join(map(str, jars))

    # The pinned Java compiler has no startup registration for this category. Seed the Java
    # registry explicitly and supply both ancestors when checking its class-ID behavior.
    wrappers, registrations = [], []
    for name, (base, index) in TOOLS.items():
        if name == "UnmarkedTool":
            continue
        if index is None:
            index = TOOLS[base][1]
        java_base = "OBJECT" if base == "Query" else base
        wrappers.append(f'''    public static class {name} extends {java_base} {{
        public {name}(IObject container) {{ super(container); }}
    }}
    public static class {name}Factory extends OBJECT.CLASS<{name}> {{
        public {name}Factory(IObject container) {{
            super(container);
            setJavaClass({name}.class);
            setAttribute("systemTool", "{index}");
        }}
        @Override public Object newObject(IObject container) {{ return new {name}(container); }}
    }}''')
        registrations.append(f"new {name}Factory(null)")
    classes = "\n\n".join(wrappers)
    factories = ", ".join(registrations)
    java = temp / "SystemToolsOracle.java"
    java.write_text(f'''import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.*;
import java.util.function.Function;
import org.zenframework.z8.server.base.table.system.SystemTools;
import org.zenframework.z8.server.engine.ApplicationServer;
import org.zenframework.z8.server.engine.IDatabase;
import org.zenframework.z8.server.engine.ISession;
import org.zenframework.z8.server.engine.Runtime;
import org.zenframework.z8.server.request.Request;
import org.zenframework.z8.server.runtime.*;
import org.zenframework.z8.server.security.IUser;

public class SystemToolsOracle {{
{classes}

    private static <T> T mock(Class<T> type, Function<String, Object> value) {{
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[] {{type}},
                                               (proxy, method, args) -> value.apply(method.getName())));
    }}

    private static List<IClass<? extends IObject>> panel(boolean admin, boolean latest) {{
        IDatabase db = mock(IDatabase.class, name -> name.equals("isLatestVersion") ? latest : null);
        IUser user = mock(IUser.class, name -> name.equals("isAdministrator") ? admin : db);
        ISession session = mock(ISession.class, name -> user);
        ApplicationServer.setRequest(new Request(session));
        return new ArrayList<>(new SystemTools.CLASS<SystemTools>().get().members());
    }}

    public static void main(String[] args) throws Exception {{
        java.lang.reflect.Field language = org.zenframework.z8.server.config.ServerConfig.class.getDeclaredField("language");
        language.setAccessible(true);
        language.set(null, "ru");
        Runtime registry = Runtime.instance();
        Method add = AbstractRuntime.class.getDeclaredMethod("addSystemTool", OBJECT.CLASS.class);
        add.setAccessible(true);
        OBJECT.CLASS<?>[] factories = {{{factories}}};
        for (OBJECT.CLASS<?> cls : factories) add.invoke(registry, cls);
        int size = registry.systemTools().size();
        add.invoke(registry, new DerivedToolFactory(null));
        if (registry.systemTools().size() != size || !registry.systemTools().containsAll(Arrays.asList(factories)))
            throw new AssertionError("Java registry must retain each class ID, including parent and child");

        Map<String, Integer> indices = new HashMap<>();
        for (OBJECT.CLASS<?> cls : factories) {{
            int index;
            try {{ index = Integer.parseInt(cls.getAttribute("systemTool")); }}
            catch (NumberFormatException ignored) {{ index = 1000; }}
            indices.put(cls.classId(), index);
        }}
        for (boolean latest : new boolean[] {{true, false}}) for (boolean admin : new boolean[] {{true, false}}) {{
            List<IClass<? extends IObject>> first = panel(admin, latest);
            List<IClass<? extends IObject>> second = panel(admin, latest);
            List<String> names = new ArrayList<>();
            List<Integer> weights = new ArrayList<>();
            for (int i = 0; i < first.size(); ++i) {{
                IClass<?> member = first.get(i);
                IClass<?> another = second.get(i);
                if (member == another || member.getContainer() != member.getOwner())
                    throw new AssertionError("panel must own fresh wrappers");
                names.add(member.getJavaClass().getSimpleName() + ":" + member.index());
                if (i + 2 < first.size() && !member.index().equals("systemTool" + i))
                    throw new AssertionError("non-consecutive Java system tool index");
                if (indices.containsKey(member.classId())) {{
                    weights.add(indices.get(member.classId()));
                    if (member.get() == another.get()) throw new AssertionError("shared tool object");
                }}
            }}
            List<Integer> expected = new ArrayList<>(indices.values());
            Collections.sort(expected);
            if (!weights.equals(latest ? expected : Collections.emptyList()))
                throw new AssertionError("wrong order or schema gating: " + weights);
            if (first.size() < 2 || !first.get(first.size() - 2).index().equals("runtime") ||
                !first.get(first.size() - 1).index().equals("generator"))
                throw new AssertionError("missing runtime or generator");
            if (!latest && first.size() != 2) throw new AssertionError("stale Java panel has extra tools");
            System.out.println("Java latest=" + latest + " admin=" + admin + " " + names);
        }}
        ApplicationServer.setRequest(null);
    }}
}}
''', encoding="utf-8")
    sources = []
    for name in ("base/table/system/SystemTools.java", "runtime/AbstractRuntime.java", "runtime/ComplexRuntime.java"):
        path = JAVA_ROOT / name
        destination = temp / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(subprocess.check_output(["git", "-C", str(original), "show", f"{PINNED}:{path.as_posix()}"]))
        sources.append(str(destination))
    # Keep the actual registry and panel while avoiding unrelated RMI bootstrapping in Domains.
    bootstrap = temp / JAVA_ROOT / "runtime/ServerRuntime.java"
    bootstrap.write_text('''package org.zenframework.z8.server.runtime;
public final class ServerRuntime extends AbstractRuntime {}
''', encoding="utf-8")
    subprocess.run(["javac", "-encoding", "UTF-8", "-source", "8", "-target", "8", "-cp", classpath,
                    "-d", str(temp), *sources, str(bootstrap), str(java)], cwd=temp, check=True)
    java_result = subprocess.run(["java", "-Dfile.encoding=UTF-8", "-cp", str(temp) + os.pathsep + classpath,
                                  "SystemToolsOracle"], cwd=temp)
    if java_result.returncode:
        raise RuntimeError("Java SystemTools oracle failed")


def build_bl(temp, runtime, bin_dir):
    source, generated = temp / "bl", temp / "generated"
    source.mkdir()
    for name, (base, index) in TOOLS.items():
        import_query = "import org.zenframework.z8.base.query.Query;\n" if base == "Query" else ""
        attributes = f'[systemTool "{index}"] ' if index is not None else ""
        (source / f"{name}.bl").write_text(f"{import_query}{attributes}[request] public class {name} extends {base} {{}}\n",
                                          encoding="utf-8")
    (source / "Probe.bl").write_text('''import org.zenframework.z8.server.base.table.system.SystemTools;
public class Probe {
    public static SystemTools panel() { SystemTools panel; return panel; }
}
''', encoding="utf-8")
    subprocess.run([str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT),
                    "--dependency", str(ROOT / "platform/bl")], check=True)
    harness = temp / "main.d"
    harness.write_text('''import z8.runtime;
import z8.database.connection : Z8PostgresDatabase;
import z8.database.postgres : Z8PostgresConnection;
import z8.database.schema : z8_postgres_create_tables;
import z8gen.Probe : Probe = Z8p_50726F6265;
import z8gen.project_registry : z8_register_project;
import std.conv : to;
import std.json : parseJSON;
import std.stdio : writeln;

enum panelName = "org.zenframework.z8.server.base.table.system.SystemTools"w;
enum legacyIndices = ["users"w, "roles"w, "jobs"w, "tables"w, "sequences"w, "files"w];
enum extensionNames = ["EarlyTool"w, "DerivedTool"w, "EqualTool"w, "SiblingTool"w,
                       "MalformedTool"w, "OverflowTool"w, "LateTool"w];
enum extensionIndices = [-10, 7, 7, 7, 1000, 1000, 1200];

Z8Object[] members(typeof(Probe.m_panel()) panel) {
    auto array = z8_nonnull(panel).f_objects().z8_erased_data();
    Z8Object[] result;
    foreach (i; 0 .. array.z8_size()) result ~= z8_nonnull(cast(Z8Object)array.z8_get(i));
    return result;
}

void checkPanel(bool admin, bool latest) {
    auto user = new Z8UserData();
    user.id = z8_guid_create(admin ? 2 : 3);
    user.administrator = admin;
    user.privileges = new Z8Privileges(Z8Access(true, true, true, true, true, true));
    if (!admin) user.privileges.setRequestAccess(z8_guid_create_name("EqualTool"w), Z8Access.init);
    user.entries = [Z8UserEntry(z8_guid_create_name(panelName), panelName, "Tools"w)];
    auto request = new Z8ApplicationRequest();
    request.session = new Z8ApplicationSession("system-tools"w, user, user);
    auto monitor = new Z8RequestMonitor();
    request.monitor = monitor;
    auto previous = z8_application_set_request(request);
    scope(exit) z8_application_set_request(previous);

    auto first = Probe.m_panel(), second = Probe.m_panel();
    auto firstMembers = members(first), secondMembers = members(second);
    assert(firstMembers.length == secondMembers.length);
    wstring[] indices, classIds, extensions;
    foreach (i, member; firstMembers) {
        indices ~= member.z8_index();
        classIds ~= member.z8_class_id();
        if (member.z8_index() == "systemTool"w ~ extensions.length.to!wstring) {
            auto identity = member.z8_class_id().to!string ~ "/" ~ member.z8_index().to!string;
            assert(member !is secondMembers[i], identity ~ " reused instance");
            assert(z8_object_container(member) is first, identity ~ " container");
            assert(member.z8_get_owner() is first, identity ~ " owner");
            assert(member.z8_get_ordinal() == i, identity ~ " ordinal");
            extensions ~= member.z8_class_id();
        }
    }
    if (latest) assert(extensions == extensionNames, extensions.to!string);
    else assert(!extensions.length, extensions.to!string);
    auto expected = latest ? ["systemTool0"w, "systemTool1"w, "systemTool2"w, "systemTool3"w] ~ legacyIndices ~
        ["systemTool4"w, "systemTool5"w, "systemTool6"w] : legacyIndices;
    assert(indices == expected ~ ["runtime"w, "generator"w], indices.to!string);

    request.parameters.z8_add("request"w, "login"w);
    request.parameters.z8_add("experimental"w, "true"w);
    z8_application_start_response(request, "login"w);
    z8_application_dispatch_request();
    z8_application_finish_response(request, monitor);
    auto userJson = parseJSON(z8_application_response_text(request).to!string)["user"];
    auto groups = userJson["data"].array;
    assert(groups.length == 1);
    wstring[] visible, expectedVisible;
    foreach (item; groups[0]["items"].array) visible ~= item["request"].str.to!wstring;
    foreach (id; classIds)
        if (admin || id != "EqualTool"w) expectedVisible ~= id;
    assert(visible == expectedVisible, visible.to!string);
    writeln("D latest=", latest, " admin=", admin, " indices=", indices, " visible=", visible);
}

void main(string[] args) {
    auto registry = new Z8RuntimeRegistry();
    z8_register_project(registry);
    z8_register_project(registry);
    auto registered = registry.systemTools();
    assert(registered.length == extensionNames.length);
    foreach (i, tool; registered) {
        assert(tool.classId == extensionNames[i]);
        assert(tool.index == extensionIndices[i]);
    }
    auto priorRegistry = z8_runtime_set_registry(registry);
    scope(exit) z8_runtime_set_registry(priorRegistry);

    auto connection = new Z8PostgresConnection(args[1]);
    scope(exit) connection.close();
    foreach (latest; [true, false]) {
        auto schema = latest ? "tool_latest"w : "tool_stale"w;
        connection.execute("CREATE SCHEMA " ~ schema.to!string);
        auto database = new Z8PostgresDatabase(connection, schema, registry);
        auto previous = z8_connection_set_current(database);
        scope(exit) z8_connection_set_current(previous);
        z8_postgres_create_tables(connection, schema, [
            z8_native_new("org.zenframework.z8.server.base.table.system.Settings"w),
            z8_native_new("org.zenframework.z8.server.base.table.system.Users"w)]);
        auto revision = database.currentRuntimeVersion();
        if (!latest) revision.number = "stale-test-version"w;
        z8_settings_save_runtime_version(revision);
        foreach (admin; [true, false]) checkPanel(admin, latest);
    }
}
''', encoding="utf-8")
    executable = temp / ("system-tool-registry.exe" if os.name == "nt" else "system-tool-registry")
    postgres_source = ROOT / "postgres/source"
    args = ["-I" + str(generated), "-I" + str(postgres_source), *import_args(),
            *map(str, sorted(generated.rglob("*.d"))), *map(str, sorted(postgres_source.rglob("*.d"))),
            str(harness), str(runtime), "-of=" + str(executable)]
    args += [str(bin_dir.parent / "lib/libpq.lib")] if os.name == "nt" else ["-L-lpq"]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    return executable


if len(sys.argv) not in (2, 3):
    raise SystemExit(__doc__)
bin_dir = postgres_bin(sys.argv[2] if len(sys.argv) == 3 else None)
with tempfile.TemporaryDirectory() as directory, runtime_library() as runtime:
    temp = Path(directory)
    java_panel(Path(sys.argv[1]).resolve(), temp)
    executable = build_bl(temp, runtime, bin_dir)
    with temporary_postgres(bin_dir) as (connection, env):
        subprocess.run([str(executable), connection], cwd=temp, env=env, check=True)
print("Generated tools, Java ordering, panel composition, and dashboard access verified")
