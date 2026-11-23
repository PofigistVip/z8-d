"""Check standard native static fields from BL against the original Java sources.

Usage: python tests/native_static_fields.py <original-z8-root>
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from runtime_support import import_args, runtime_library

ROOT = Path(__file__).resolve().parents[1]
BL_ROOT = ROOT / "vendor/z8/org.zenframework.z8.lang/src/bl"
COMPILER = ROOT / ("z8d.exe" if os.name == "nt" else "z8d")
JAVA_ROOT = "org.zenframework.z8.server/src/main/java/org/zenframework/z8/server"
PINNED = "777acbd3b32a94b4cd09b44ba313492189ef3fd8"
LEGACY_JSON = "092249a2a5b9f57e437f77a70874052a215ee034"
TYPES = {"json.Json": 169, "file.FileConverter": 8, "entity.EntityParser": 8, "sql.Database": 6}
DECLARATION = re.compile(r"^[ \t]*((?:(?:public|static|final)\s+)*)string\s+(\w+)\s*(?:=\s*([^;]+))?;", re.M)


def declarations(text, implicit_static=False):
    for modifiers, name, initializer in DECLARATION.findall(text):
        if implicit_static or "static" in modifiers.split():
            yield name, initializer, "final" in modifiers.split()


def java_values(original, revision, path, protocol=None):
    java = subprocess.check_output(
        ["git", "-C", str(original), "show", f"{revision}:{JAVA_ROOT}/{path}.java"],
        encoding="utf-8-sig",
    )
    values = {}
    for name, initializer, _ in declarations(java, implicit_static=path == "json/Json"):
        if initializer.startswith('new string("'):
            values[name] = json.loads(initializer.removeprefix("new string(").removesuffix(")"))
        elif protocol is not None and initializer.startswith("org.zenframework.z8.server.json.Json."):
            values[name] = protocol[initializer.rsplit(".", 1)[1]]
    return values


def expected_fields(original):
    expected, read_only = {}, set()
    for qualified_type, count in TYPES.items():
        path = qualified_type.replace(".", "/")
        if qualified_type == "json.Json":
            # The BL declarations retain 47 keys removed from the Java class.
            legacy_protocol = java_values(original, LEGACY_JSON, "json/Json")
            legacy = java_values(original, LEGACY_JSON, "base/json/Json", legacy_protocol)
            protocol = java_values(original, PINNED, "json/Json")
            values = legacy | protocol | java_values(original, PINNED, "base/json/Json", protocol)
        else:
            values = java_values(original, PINNED, f"base/{path}")
        bl = BL_ROOT / f"org/zenframework/z8/base/{path}.bl"
        members = list(declarations(bl.read_text(encoding="utf-8-sig")))
        assert len(members) == len({name for name, _, _ in members}) == count, qualified_type
        for name, _, final in members:
            key = f"{qualified_type.rsplit('.', 1)[1]}.{name}"
            expected[key] = values[name]
            if final:
                read_only.add(key)
    assert len(expected) == 191 and len(read_only) == 16
    return expected, read_only


def check_fields(temp, expected, read_only, runtime):
    source = temp / "bl"
    source.mkdir()
    probe = source / "Probe.bl"
    generated = temp / "generated"
    imports = "\n".join(f"import org.zenframework.z8.base.{name};" for name in TYPES)
    writable = {index: field for index, field in enumerate(expected) if field not in read_only}
    setters = "\n".join(
        f"        if (index == {index}) {{ {field} = value; return; }}"
        for index, field in writable.items()
    )
    probe.write_text(f'''{imports}
import org.zenframework.z8.base.json.JsonObject;

public class Probe {{
    public static string[] read() {{
        string[] values = {{{", ".join(expected)}}};
        return values;
    }}
    public static void write(int index, string value) {{
{setters}
        throw "unknown writable field";
    }}
    public static bool checkDatabaseSchema() {{
        string original = Database.Schema;
        Database.Schema = "outputSchema";
        try {{
            JsonObject input;
            input.set("schema", "public");
            input.set("outputSchema", "wrong");
            Database database = Database.fromJson(input);
            JsonObject output = database.toJson();
            return !output.has("schema") && output.getString("outputSchema") == "public";
        }} finally {{
            Database.Schema = original;
        }}
    }}
}}
''', encoding="utf-8")
    project = [str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT)]
    subprocess.run(project, check=True)
    harness = temp / "main.d"
    labels = ", ".join(json.dumps(name) for name in expected)
    values = ", ".join(json.dumps(value) + "w" for value in expected.values())
    indices = ", ".join(str(index) for index in writable)
    harness.write_text(f'''import z8.runtime;
import z8gen.Probe : Probe = Z8p_50726F6265;

void main() {{
    string[] names = [{labels}];
    wstring[] expected = [{values}];
    int[] writable = [{indices}];
    enum replacement = "native static field changed"w;

    void check(int changed = -1) {{
        auto actual = Probe.m_read();
        assert(actual.z8_size() == expected.length);
        foreach (index, value; expected)
            assert(actual.z8_get(index) == (index == changed ? replacement : value), names[index]);
    }}

    check();
    foreach (index; writable) {{
        auto field = z8_optional_wrap(cast(long)index);
        Probe.m_write(field, replacement);
        check(index);
        Probe.m_write(field, expected[index]);
        check();
    }}
    assert(z8_optional_require(Probe.m_checkDatabaseSchema()));
}}
''', encoding="utf-8")
    binary = temp / ("probe.exe" if os.name == "nt" else "probe")
    args = ["-I" + str(generated), *import_args(), *map(str, sorted(generated.rglob("*.d"))),
            str(harness), str(runtime), "-of=" + str(binary)]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    subprocess.run([str(binary)], cwd=temp, check=True)
    for field in sorted(read_only):
        probe.write_text(f'''{imports}
public class Probe {{
    public static void write() {{ {field} = "forbidden"; }}
}}
''', encoding="utf-8")
        result = subprocess.run(project, capture_output=True, encoding="utf-8")
        assert result.returncode != 0 and "cannot assign to a final native field" in result.stderr, (field, result.stderr)


if len(sys.argv) != 2:
    raise SystemExit(__doc__)
expected, read_only = expected_fields(Path(sys.argv[1]).resolve())
with tempfile.TemporaryDirectory() as directory, runtime_library() as runtime:
    check_fields(Path(directory), expected, read_only, runtime)
print("Verified 191 static native fields, including 175 writable fields and 16 final fields")
