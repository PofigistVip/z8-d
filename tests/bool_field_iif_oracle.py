"""Compare all BoolField.IIF overloads with Java and evaluate both SQL renderings.

Usage: python tests/bool_field_iif_oracle.py <original-z8-root> [postgres-bin-directory]
The PostgreSQL installation must include PostGIS.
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
FIELDS = {
    "bool": "BoolField", "date": "DateField", "datespan": "DatespanField", "decimal": "DecimalField",
    "guid": "GuidField", "int": "IntField", "string": "StringField", "geometry": "GeometryField",
}


def fields():
    yield "flag", "BoolField"
    for kind, field_type in FIELDS.items():
        for arm in ("yes", "no"):
            yield f"{arm}_{kind}", field_type


def bl_sql(temp, runtime):
    source, generated = temp / "bl", temp / "generated"
    source.mkdir()
    imports = "\n".join(f"import org.zenframework.z8.base.table.value.{field_type};" for field_type in FIELDS.values())
    members = "\n".join(f"    public {field_type} {name};" for name, field_type in fields())
    methods = "\n".join(f'''    public sql_{kind} choose_{kind}() {{
        return flag.IIF(yes_{kind}.sql_{kind}(), no_{kind}.sql_{kind}());
    }}''' for kind in FIELDS)
    (source / "Probe.bl").write_text(f'''{imports}
public class Probe {{
{members}
{methods}
}}
''', encoding="utf-8")
    subprocess.run([str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT)], check=True)
    harness = temp / "main.d"
    bindings = "\n".join(f'    z8_field_bind_sql(probe.f_{name}, "t"w, "{name}"w);' for name, _ in fields())
    printers = "\n".join(f"    writeln(z8_sql_{kind}_format(probe.m_choose_{kind}()));" for kind in FIELDS)
    harness.write_text(f'''import z8.runtime;
import z8gen.Probe : Probe = Z8p_50726F6265;
import std.stdio : writeln;

void main() {{
    auto probe = z8_nonnull(z8_new!Probe());
{bindings}
{printers}
    writeln(z8_sql_bool_format(probe.m_choose_bool(), true));
}}
''', encoding="utf-8")
    executable = temp / ("bool-field-iif.exe" if os.name == "nt" else "bool-field-iif")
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
    declarations = []
    for name, field_type in fields():
        java_type = "IntegerField" if field_type == "IntField" else field_type
        declarations.append(f'        {java_type} {name} = new {java_type}(null);')
        declarations.append(f'        options.setFieldAlias({name}, "t.\\\"{name}\\\"");')
    setup = "\n".join(declarations)
    # The original BL compiler calls operatorPriority when returning an SQL expression.
    select = ",\n".join(f"            flag.z8_IIF(yes_{kind}.sql_{kind}(), no_{kind}.sql_{kind}()).operatorPriority()"
                        for kind in FIELDS)
    java = temp / "IifOracle.java"
    java.write_text(f'''import org.zenframework.z8.server.base.table.value.*;
import org.zenframework.z8.server.db.DatabaseVendor;
import org.zenframework.z8.server.db.sql.FormatOptions;
import org.zenframework.z8.server.db.sql.SqlToken;

public class IifOracle {{
    public static void main(String[] args) throws Exception {{
        java.lang.reflect.Field language = org.zenframework.z8.server.config.ServerConfig.class.getDeclaredField("language");
        language.setAccessible(true);
        language.set(null, "ru");
        FormatOptions options = new FormatOptions();
        options.disableAggregation();
{setup}
        SqlToken[] expressions = {{
{select}
        }};
        for (SqlToken expression : expressions)
            System.out.println(expression.format(DatabaseVendor.Postgres, options, false));
        System.out.println(expressions[0].format(DatabaseVendor.Postgres, options, true));
    }}
}}
''', encoding="utf-8")
    sources = []
    for name in ("base/table/value/BoolField.java", "db/sql/SqlField.java", "db/sql/functions/If.java",
                 "db/sql/functions/CaseToken.java", "db/sql/functions/BaseCaseToken.java"):
        path = JAVA_ROOT / name
        destination = temp / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(subprocess.check_output(["git", "-C", str(original), "show", f"{PINNED}:{path.as_posix()}"]))
        sources.append(str(destination))
    subprocess.run(["javac", "-encoding", "UTF-8", "-source", "8", "-target", "8", "-cp", classpath,
                    "-d", str(temp), *sources, str(java)], cwd=temp, check=True)
    return subprocess.check_output(["java", "-Dfile.encoding=UTF-8", "-cp", str(temp) + os.pathsep + classpath,
                                    "IifOracle"], cwd=temp, encoding="utf-8").splitlines()


def evaluate(bin_dir, connection, env, expressions):
    projections = ",\n       ".join([*expressions[:7], f"ST_AsEWKT({expressions[7]})", expressions[8]])
    sql = f'''CREATE EXTENSION IF NOT EXISTS postgis;
WITH flags(seq, status, flag) AS (
    VALUES (1, 'true', 1::smallint), (2, 'false', 0::smallint), (3, 'null', NULL::smallint)
), operands(yes_bool, no_bool, yes_date, no_date, yes_datespan, no_datespan,
            yes_decimal, no_decimal, yes_guid, no_guid, yes_int, no_int,
            yes_string, no_string, yes_geometry, no_geometry) AS (
    VALUES (1::smallint, 0::smallint, 1704067200000::bigint, 1893456000000::bigint,
            1234::bigint, 5678::bigint, 12.25::numeric, -98.75::numeric,
            '00000000-0000-0000-0000-000000000001'::uuid, '00000000-0000-0000-0000-000000000002'::uuid,
            42::bigint, -7::bigint, 'yes: O''Reilly'::varchar, 'no: text'::varchar,
            ST_GeomFromText('POINT(1 2)', 4326), ST_GeomFromText('POINT(3 4)', 4326))
), t AS (SELECT * FROM flags CROSS JOIN operands)
SELECT status,
       {projections}
FROM t ORDER BY seq;
'''
    psql = bin_dir / ("psql.exe" if os.name == "nt" else "psql")
    process = subprocess.run([str(psql), "-X", "-q", "--csv", "-t", "-v", "ON_ERROR_STOP=1", "-d", connection],
                             env=env, input=sql, encoding="utf-8", capture_output=True)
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
    assert len(expected_sql) == len(actual_sql) == len(FIELDS) + 1
    for kind, java_expression, bl_expression in zip([*FIELDS, "bool predicate"], expected_sql, actual_sql):
        print(f"{kind}\n  Java  {java_expression}\n  D     {bl_expression}")
    assert actual_sql == expected_sql
    with temporary_postgres(bin_dir) as (connection, env):
        java_rows = evaluate(bin_dir, connection, env, expected_sql)
        bl_rows = evaluate(bin_dir, connection, env, actual_sql)
    yes = ["1", "1704067200000", "1234", "12.25", "00000000-0000-0000-0000-000000000001",
           "42", "yes: O'Reilly", "SRID=4326;POINT(1 2)", "t"]
    no = ["0", "1893456000000", "5678", "-98.75", "00000000-0000-0000-0000-000000000002",
          "-7", "no: text", "SRID=4326;POINT(3 4)", "f"]
    print("PostgreSQL columns:", ["flag", *FIELDS, "bool predicate"])
    print("Java rows:", java_rows)
    print("D rows:", bl_rows)
    assert java_rows == bl_rows == [["true", *yes], ["false", *no], ["null", *no]]
print("All 8 BoolField.IIF overloads match Java SQL and PostgreSQL results")
