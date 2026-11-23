"""Compare all 12 BL Json.getFilter overloads with the pinned Java implementation.

Usage: python tests/json_filter_oracle.py <original-z8-root>
The original checkout's server JAR supplies dependencies for the pinned Java sources.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from runtime_support import import_args, runtime_library

ROOT = Path(__file__).resolve().parents[1]
COMPILER = ROOT / ("z8d.exe" if os.name == "nt" else "z8d")
BL_ROOT = ROOT / "vendor/z8/org.zenframework.z8.lang/src/bl"
PINNED = "777acbd3b32a94b4cd09b44ba313492189ef3fd8"
SERVER = Path("org.zenframework.z8.server")
JAVA_PACKAGE = SERVER / "src/main/java/org/zenframework/z8/server"
PAYLOAD = json.dumps('quote" slash\\ line\n tab\t </tag> café\u2001', ensure_ascii=False)

OVERLOADS = [
    f"{target}, {args}"
    for target in ("name", "field")
    for args in ("scalar", "values", "oper, scalar", "oper, values",
                 "oper, scalar, conjunction", "oper, values, conjunction")
]
CASES = OVERLOADS + ["name, none", "field, escaped", "name, empty", "field, oper, empty, conjunction"]
NULL_ARRAY_CASES = [args.replace("values", "absent") for args in OVERLOADS if "values" in args]
REJECTED = "null collection rejected"
ACCEPTED = "null collection accepted"


def bl_results(temp, runtime):
    source = temp / "bl"
    source.mkdir()
    (source / "ProbeForm.bl").write_text('''import org.zenframework.z8.base.table.value.StringField;
public class ProbeForm { public StringField title; }
''', encoding="utf-8")
    calls = ",\n".join(f"            Json.getFilter({args}).toString()" for args in CASES)
    null_calls = "\n".join(f'''        try {{
            Json.getFilter({args});
            results.add({json.dumps(ACCEPTED)});
        }} catch (exception expected) {{
            results.add({json.dumps(REJECTED)});
        }}''' for args in NULL_ARRAY_CASES)
    (source / "Probe.bl").write_text(f'''import org.zenframework.z8.base.json.Json;
import org.zenframework.z8.base.table.value.Field;

public class Probe {{
    public ProbeForm form;
    public string[] run() {{
        Field field = form.title;
        string name = "name";
        string oper = "ne";
        string conjunction = "or";
        primary scalar = decimal.parse("12.50");
        primary none = null;
        primary escaped = {PAYLOAD};
        file attachment = new file;
        attachment.name = "report.txt";
        attachment.path = "files/report.txt";
        attachment.size = 42;
        attachment.time = date.Min;
        attachment.details["language"] = "русский";
        primary[] values = {{42, true, escaped, null, scalar, guid.create(5), date.Min, attachment}};
        primary[] empty = {{}};
        primary[] absent = null;
        string[] results = {{
{calls}
        }};
{null_calls}
        return results;
    }}
}}
''', encoding="utf-8")
    generated = temp / "generated"
    subprocess.run([str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT)], check=True)
    harness = temp / "main.d"
    harness.write_text('''import z8.runtime;
import z8gen.Probe : Probe = Z8p_50726F6265;
import std.stdio : writeln;
void main() {
    auto rows = z8_nonnull(z8_new!Probe()).m_run();
    foreach (index; 0 .. rows.z8_size()) writeln(rows.z8_get(index));
}
''', encoding="utf-8")
    binary = temp / ("json-filter.exe" if os.name == "nt" else "json-filter")
    args = ["-I" + str(generated), *import_args(), *map(str, sorted(generated.rglob("*.d"))),
            str(harness), str(runtime), "-of=" + str(binary)]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    return subprocess.check_output([str(binary)], cwd=temp, encoding="utf-8").splitlines()


def java_results(original, temp):
    server_jars = sorted((original / SERVER / "target/libs").glob("*.jar"))
    if not server_jars:
        raise SystemExit("Original server JAR not found")
    cache = Path.home() / ".gradle/caches/modules-2/files-2.1"
    dependencies = [jar for jar in (cache / "org.zenframework.z8.dependencies.commons").rglob("*.jar")
                    if not jar.name.endswith("-sources.jar")]
    dependencies += list((cache / "commons-logging/commons-logging").rglob("*.jar"))
    classpath = os.pathsep.join(map(str, [*server_jars, *dependencies]))
    java = temp / "FilterOracle.java"
    calls = "\n".join(f"        System.out.println(Json.z8_getFilter({args}).get().toString());" for args in CASES)
    null_calls = "\n".join(f'''        try {{
            Json.z8_getFilter({args});
            System.out.println({json.dumps(ACCEPTED)});
        }} catch (NullPointerException expected) {{
            System.out.println({json.dumps(REJECTED)});
        }}''' for args in NULL_ARRAY_CASES)
    java.write_text(f'''import org.zenframework.z8.server.base.json.Json;
import org.zenframework.z8.server.base.table.value.StringField;
import org.zenframework.z8.server.runtime.OBJECT;
import org.zenframework.z8.server.runtime.RCollection;
import org.zenframework.z8.server.types.*;

public class FilterOracle {{
    public static void main(String[] args) throws Exception {{
        java.lang.reflect.Field language = org.zenframework.z8.server.config.ServerConfig.class.getDeclaredField("language");
        language.setAccessible(true);
        language.set(null, "ru");
        OBJECT holder = new OBJECT.CLASS<OBJECT>(null).get();
        OBJECT.CLASS<OBJECT> form = new OBJECT.CLASS<OBJECT>(holder);
        form.setIndex("form");
        StringField.CLASS<StringField> field = new StringField.CLASS<StringField>(form.get());
        field.setIndex("title");
        string name = new string("name");
        string oper = new string("ne");
        string conjunction = new string("or");
        primary scalar = new decimal("12.50");
        primary none = null;
        primary escaped = new string({PAYLOAD});
        file attachment = new file();
        attachment.name = new string("report.txt");
        attachment.path = new string("files/report.txt");
        attachment.size = new integer(42);
        attachment.time = date.Min;
        attachment.details.put(new string("language"), new string("русский"));
        RCollection<primary> values = new RCollection<primary>();
        values.add(new integer(42)); values.add(new bool(true)); values.add(escaped);
        values.add((primary)null); values.add(scalar); values.add(guid.create(5)); values.add(date.Min);
        values.add(attachment);
        RCollection<primary> empty = new RCollection<primary>();
        RCollection<primary> absent = null;
{calls}
{null_calls}
    }}
}}
''', encoding="utf-8")
    paths = [JAVA_PACKAGE / name for name in (
        "base/json/Json.java", "base/json/parser/JsonObject.java", "base/json/parser/JsonArray.java",
        "json/Json.java", "json/parser/JsonObject.java", "json/parser/JsonArray.java", "json/parser/JsonUtils.java",
        "types/file.java", "types/binary.java", "types/date.java", "types/decimal.java",
    )]
    paths.append(Path("org.zenframework.z8.boot/src/main/java/org/zenframework/z8/rmi/ObjectIO.java"))
    sources = []
    for path in paths:
        destination = temp / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(subprocess.check_output(["git", "-C", str(original), "show", f"{PINNED}:{path.as_posix()}"]))
        sources.append(str(destination))
    subprocess.run(["javac", "-encoding", "UTF-8", "-source", "8", "-target", "8", "-cp", classpath,
                    "-d", str(temp), *sources, str(java)], cwd=temp, check=True)
    return subprocess.check_output(["java", "-Dfile.encoding=UTF-8", "-Duser.timezone=UTC", "-cp",
                                    str(temp) + os.pathsep + classpath, "FilterOracle"], cwd=temp,
                                   encoding="utf-8").splitlines()


if len(sys.argv) != 2:
    raise SystemExit(__doc__)
with tempfile.TemporaryDirectory() as directory, runtime_library() as runtime:
    temp = Path(directory)
    expected = java_results(Path(sys.argv[1]).resolve(), temp)
    actual = bl_results(temp, runtime)
    assert len(expected) == len(actual) == len(CASES) + len(NULL_ARRAY_CASES), (expected, actual)
    assert expected[len(CASES):] == [REJECTED] * len(NULL_ARRAY_CASES)
    assert actual[len(CASES):] == expected[len(CASES):]
    for args, java_row, bl_row in zip(CASES, expected, actual):
        java_filter, bl_filter = json.loads(java_row), json.loads(bl_row)
        if args.startswith("field,"):
            assert java_filter["property"] == "form.title", java_filter
        # Keep types and the exact string encoding of collection values, while ignoring object key order.
        assert json.dumps(java_filter, sort_keys=True) == json.dumps(bl_filter, sort_keys=True), (args, java_row, bl_row)
print("All 12 Json.getFilter overloads and null, empty, and escaping cases match Java")
