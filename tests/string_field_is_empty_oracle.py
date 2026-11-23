"""Compare StringField.isEmpty and TextField.isEmpty with Java and PostgreSQL.

Usage: python tests/string_field_is_empty_oracle.py <original-z8-root> [postgres-bin-directory]
"""
import csv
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


def bl_sql(temp, runtime):
    source, generated = temp / "bl", temp / "generated"
    source.mkdir()
    (source / "Probe.bl").write_text('''import org.zenframework.z8.base.table.value.StringField;
import org.zenframework.z8.base.table.value.TextField;

public class Probe {
    public StringField title;
    public TextField memo;
    public sql_bool emptyTitle() { return title.isEmpty(); }
    public sql_bool emptyMemo() { return memo.isEmpty(); }
}
''', encoding="utf-8")
    subprocess.run([str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT)], check=True)
    harness = temp / "main.d"
    harness.write_text('''import z8.runtime;
import z8gen.Probe : Probe = Z8p_50726F6265;
import std.stdio : writeln;

void main() {
    auto probe = z8_nonnull(z8_new!Probe());
    z8_field_bind_sql(probe.f_title, "t"w, "title"w);
    z8_field_bind_sql(probe.f_memo, "t"w, "memo"w);
    foreach (expression; [probe.m_emptyTitle(), probe.m_emptyMemo()])
        foreach (logical; [false, true]) writeln(z8_sql_bool_format(expression, logical));
}
''', encoding="utf-8")
    executable = temp / ("is-empty.exe" if os.name == "nt" else "is-empty")
    args = ["-I" + str(generated), *import_args(), *map(str, sorted(generated.rglob("*.d"))),
            str(harness), str(runtime), "-of=" + str(executable)]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    return subprocess.check_output([str(executable)], cwd=temp, encoding="utf-8").splitlines()


def java_sql(original, temp):
    jars = sorted((original / SERVER / "target/libs").glob("*.jar"))
    if not jars:
        raise SystemExit("Original server JAR not found")
    cache = Path.home() / ".gradle/caches/modules-2/files-2.1"
    for dependency in ("org.zenframework.z8.dependencies.commons", "commons-logging/commons-logging"):
        jars.extend(jar for jar in (cache / dependency).rglob("*.jar") if not jar.name.endswith("-sources.jar"))
    classpath = os.pathsep.join(map(str, jars))
    java = temp / "IsEmptyOracle.java"
    java.write_text(r'''import org.zenframework.z8.server.base.table.value.StringField;
import org.zenframework.z8.server.base.table.value.TextField;
import org.zenframework.z8.server.db.DatabaseVendor;
import org.zenframework.z8.server.db.sql.FormatOptions;
import org.zenframework.z8.server.types.sql.sql_bool;

public class IsEmptyOracle {
    public static void main(String[] args) throws Exception {
        java.lang.reflect.Field language = org.zenframework.z8.server.config.ServerConfig.class.getDeclaredField("language");
        language.setAccessible(true);
        language.set(null, "ru");
        FormatOptions options = new FormatOptions();
        options.disableAggregation();
        StringField title = new StringField(null);
        TextField memo = new TextField(null);
        options.setFieldAlias(title, "t.\"title\"");
        options.setFieldAlias(memo, "t.\"memo\"");
        // A BL return groups the SQL result through operatorPriority.
        for (sql_bool expression : new sql_bool[] {title.z8_isEmpty().operatorPriority(), memo.z8_isEmpty().operatorPriority()})
            for (boolean logical : new boolean[] {false, true})
                System.out.println(expression.format(DatabaseVendor.Postgres, options, logical));
    }
}
''', encoding="utf-8")
    sources = []
    for name in ("base/table/value/StringField.java", "base/table/value/TextField.java", "types/sql/sql_string.java",
                 "db/sql/SqlField.java", "db/sql/functions/string/IsEmpty.java", "db/sql/functions/conversion/ToString.java"):
        path = JAVA_ROOT / name
        destination = temp / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(subprocess.check_output(["git", "-C", str(original), "show", f"{PINNED}:{path.as_posix()}"]))
        sources.append(str(destination))
    subprocess.run(["javac", "-encoding", "UTF-8", "-source", "8", "-target", "8", "-cp", classpath,
                    "-d", str(temp), *sources, str(java)], cwd=temp, check=True)
    return subprocess.check_output(["java", "-Dfile.encoding=UTF-8", "-cp", str(temp) + os.pathsep + classpath,
                                    "IsEmptyOracle"], cwd=temp, encoding="utf-8").splitlines()


def evaluate(bin_dir, connection, env, expressions):
    projection = ",\n       ".join(expressions)
    sql = f'''WITH entries(seq, sample, title, memo_text) AS (
    VALUES (1, 'null', NULL::varchar, NULL::text), (2, 'empty', '', ''), (3, 'spaces', '   ', '   '),
           (4, 'text', 'title', 'memo'), (5, 'utf8', 'Заголовок', 'Привет'),
           (6, 'title-only-empty', '', 'memo'), (7, 'memo-only-empty', 'title', '')
), t AS (SELECT seq, sample, title, convert_to(memo_text, 'UTF8') AS memo FROM entries)
SELECT sample,
       {projection}
FROM t ORDER BY seq;
'''
    psql = bin_dir / ("psql.exe" if os.name == "nt" else "psql")
    process = subprocess.run([str(psql), "-X", "-q", "--csv", "-t", "-v", "ON_ERROR_STOP=1", "-d", connection],
                             env={**env, "PGCLIENTENCODING": "UTF8"}, input=sql, encoding="utf-8", capture_output=True)
    if process.returncode:
        raise RuntimeError(process.stderr)
    return list(csv.reader(process.stdout.splitlines()))


if len(sys.argv) not in (2, 3):
    raise SystemExit(__doc__)
bin_dir = postgres_bin(sys.argv[2] if len(sys.argv) == 3 else None)
with tempfile.TemporaryDirectory() as directory, runtime_library() as runtime:
    temp = Path(directory)
    expected_sql = java_sql(Path(sys.argv[1]).resolve(), temp)
    actual_sql = bl_sql(temp, runtime)
    labels = ("StringField value", "StringField predicate", "TextField value", "TextField predicate")
    assert len(expected_sql) == len(actual_sql) == len(labels)
    for label, java_expression, bl_expression in zip(labels, expected_sql, actual_sql):
        print(f"{label}\n  Java  {java_expression}\n  D     {bl_expression}")
    assert actual_sql == expected_sql
    with temporary_postgres(bin_dir) as (connection, env):
        java_rows = evaluate(bin_dir, connection, env, expected_sql)
        bl_rows = evaluate(bin_dir, connection, env, actual_sql)
    print("PostgreSQL columns:", ("sample", *labels))
    print("Java rows:", java_rows)
    print("D rows:", bl_rows)
    assert java_rows == bl_rows == [
        ["null", "1", "t", "1", "t"], ["empty", "1", "t", "1", "t"], ["spaces", "0", "f", "0", "f"],
        ["text", "0", "f", "0", "f"], ["utf8", "0", "f", "0", "f"],
        ["title-only-empty", "1", "t", "0", "f"], ["memo-only-empty", "0", "f", "1", "t"],
    ]
print("StringField.isEmpty and TextField.isEmpty match Java SQL and PostgreSQL results")
