"""Verify transactional cleanup of obsolete registry metadata and permissions.

Usage: python tests/postgres_registry_cleanup.py [postgres-bin-directory]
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


def build_fixture(temp, runtime, bin_dir):
    source, generated = temp / "bl", temp / "generated"
    source.mkdir()
    imports = """import org.zenframework.z8.base.table.Table;
import org.zenframework.z8.base.table.value.StringField;
"""
    fixtures = {
        "LiveBase": imports + '''[name "LiveRecords"] public class LiveBase extends Table {
    [name "Keep"] public StringField keep;
}''',
        "OldLive": imports + '''public class OldLive extends LiveBase {
    [name "Obsolete"] public StringField obsolete;
}''',
        "CurrentLive": imports + '''public class CurrentLive extends LiveBase {
    [name "Added"] public StringField added;
}''',
        "RetiredTable": imports + '''[name "RetiredRecords"] public class RetiredTable extends Table {
    [name "Retained Data"] public StringField data;
}''',
        "NewTable": imports + '[name "NewRecords"] public class NewTable extends Table {}',
        "LiveRequest": "[request] public class LiveRequest {}",
        "RetiredRequest": "[request] public class RetiredRequest {}",
        "NewRequest": "[request] public class NewRequest {}",
        "RetiredEntry": "[entry] public class RetiredEntry {}",
        "RetiredJob": '''import org.zenframework.z8.base.Executable;
[job "0 * * * *"] public class RetiredJob extends Executable {}''',
    }
    for name, contents in fixtures.items():
        (source / f"{name}.bl").write_text(contents, encoding="utf-8")
    subprocess.run([str(COMPILER), "project", str(source), str(generated), "--dependency", str(BL_ROOT),
                    "--dependency", str(ROOT / "platform/bl")], check=True)
    harness = temp / "main.d"
    harness.write_text('''import z8.runtime;
import z8.database.bootstrap : z8_postgres_reconcile_registered;
import z8.database.metadata : z8_postgres_sync_registry;
import z8.database.postgres : Z8PostgresConnection, Z8PostgresException, Z8PostgresParameter;
import std.algorithm.searching : canFind;
import std.conv : to;
import std.stdio : writeln;

enum schema = "cleanup"w;
enum zero = "00000000-0000-0000-0000-000000000000";
enum metadata = ["SystemTables", "SystemFields", "SystemRequests", "SystemRoleTableAccess",
                 "SystemRoleFieldAccess", "SystemRoleRequestAccess"];
enum related = ["SystemRoles", "SystemSettings", "SystemEntries", "SystemJobs", "SystemScheduledJobs"];

Z8Object[] frameworkTables() {
    enum prefix = "org.zenframework.z8.server.base.table.system."w;
    Z8Object[] result;
    foreach (name; ["Roles"w, "Settings"w, "Tables"w, "Fields"w, "Requests"w, "RoleTableAccess"w,
                    "RoleFieldAccess"w, "RoleRequestAccess"w, "Entries"w, "Jobs"w, "ScheduledJobs"w, "Users"w])
        result ~= z8_native_new(prefix ~ name);
    return result;
}

void main(string[] args) {
    auto db = new Z8PostgresConnection(args[1]);
    scope(exit) db.close();
    db.execute("CREATE SCHEMA cleanup");
    auto oldRegistry = new Z8RuntimeRegistry();
    oldRegistry.registerTable(z8_object_new_instance("OldLive"w));
    oldRegistry.registerTable(z8_object_new_instance("RetiredTable"w));
    oldRegistry.registerRequest(z8_object_new_instance("LiveRequest"w));
    oldRegistry.registerRequest(z8_object_new_instance("RetiredRequest"w));
    oldRegistry.registerEntry(z8_object_new_instance("RetiredEntry"w));
    oldRegistry.registerJob(z8_object_new_instance("RetiredJob"w));
    z8_postgres_reconcile_registered(db, schema, oldRegistry, frameworkTables());

    string value(string sql, Z8PostgresParameter[] parameters = null) {
        return db.execute(sql, parameters).rows[0][0].text;
    }
    string contents(string table, string where = "TRUE", Z8PostgresParameter[] parameters = null) {
        return value(`SELECT COALESCE(jsonb_agg(to_jsonb(item) ORDER BY "RecordId"), '[]'::jsonb)::text FROM cleanup."` ~
            table ~ `" AS item WHERE ` ~ where, parameters);
    }
    string[] snapshot(string[] tables, string where = "TRUE") {
        string[] result;
        foreach (table; tables) result ~= contents(table, where);
        return result;
    }
    Z8PostgresParameter key(wstring name) { return Z8PostgresParameter.value(z8_guid_to_string(z8_guid_create_name(name)).to!string); }
    auto live = key("LiveRecords"w), retired = key("RetiredRecords"w), liveRequest = key("LiveRequest"w), retiredRequest = key("RetiredRequest"w);
    auto keep = Z8PostgresParameter.value(value(`SELECT "RecordId" FROM cleanup."SystemFields" WHERE "Table" = $1::uuid AND "Name" = 'Keep'`, [live]));
    auto obsolete = Z8PostgresParameter.value(value(`SELECT "RecordId" FROM cleanup."SystemFields" WHERE "Table" = $1::uuid AND "Name" = 'Obsolete'`, [live]));
    auto roleCount = value(`SELECT count(*) FROM cleanup."SystemRoles" WHERE "RecordId" <> '` ~ zero ~ `'`);
    assert(roleCount.to!int >= 2);
    assert(value(`SELECT count(*) FROM cleanup."SystemRoleTableAccess" WHERE "Table" = $1::uuid`, [retired]) == roleCount);
    assert(value(`SELECT count(*) FROM cleanup."SystemRoleFieldAccess" WHERE "Field" = $1::uuid`, [obsolete]) == roleCount);
    assert(value(`SELECT count(*) FROM cleanup."SystemRoleRequestAccess" WHERE "Request" = $1::uuid`, [retiredRequest]) == roleCount);

    db.execute(`UPDATE cleanup."SystemRoleTableAccess" SET "Read" = 0, "Write" = 1 WHERE "RecordId" =
        (SELECT "RecordId" FROM cleanup."SystemRoleTableAccess" WHERE "Table" = $1::uuid ORDER BY "Role" LIMIT 1)`, [live]);
    db.execute(`UPDATE cleanup."SystemRoleFieldAccess" SET "Read" = 0, "Write" = 1 WHERE "RecordId" =
        (SELECT "RecordId" FROM cleanup."SystemRoleFieldAccess" WHERE "Field" = $1::uuid ORDER BY "Role" DESC LIMIT 1)`, [keep]);
    db.execute(`UPDATE cleanup."SystemRoleRequestAccess" SET "Execute" = 0 WHERE "RecordId" =
        (SELECT "RecordId" FROM cleanup."SystemRoleRequestAccess" WHERE "Request" = $1::uuid ORDER BY "Role" LIMIT 1)`, [liveRequest]);
    string[] retainedGrants() {
        return [contents("SystemRoleTableAccess", `"Table" = $1::uuid`, [live]),
                contents("SystemRoleFieldAccess", `"Field" = $1::uuid`, [keep]),
                contents("SystemRoleRequestAccess", `"Request" = $1::uuid`, [liveRequest])];
    }
    auto grants = retainedGrants();
    db.execute(`INSERT INTO cleanup."RetiredRecords" ("RecordId", "Retained Data") VALUES
        ('00000000-0000-0000-0000-000000000201', 'preserve retired table')`);
    db.execute(`INSERT INTO cleanup."LiveRecords" ("RecordId", "Keep", "Obsolete") VALUES
        ('00000000-0000-0000-0000-000000000202', 'preserve live table', 'preserve old column')`);
    auto supplied = new Z8RuntimeRegistry();
    supplied.registerTable(z8_object_new_instance("OldLive"w));
    supplied.registerRequest(z8_object_new_instance("LiveRequest"w));
    supplied.registerRequest(z8_object_new_instance("RetiredRequest"w));
    auto suppliedRows = snapshot(metadata);
    z8_postgres_reconcile_registered(db, schema, supplied, frameworkTables() ~ z8_object_new_instance("RetiredTable"w));
    assert(snapshot(metadata) == suppliedRows, "host-supplied table and its permissions must be preserved");

    auto originalRows = snapshot(metadata ~ related);
    auto sentinelFilter = `"RecordId" = '` ~ zero ~ `'`;
    auto sentinels = snapshot(metadata, sentinelFilter);
    foreach (sentinel; sentinels) assert(sentinel != "[]");
    enum deferred = ["SystemEntries", "SystemJobs", "SystemScheduledJobs"];
    auto deferredRows = snapshot(deferred);
    foreach (table; deferred) assert(contents(table, `"RecordId" <> '` ~ zero ~ `'`) != "[]");

    auto empty = new Z8RuntimeRegistry();
    z8_postgres_sync_registry(db, schema, empty);
    assert(snapshot(metadata ~ related) == originalRows, "partial sync must preserve the existing registry");

    auto current = new Z8RuntimeRegistry();
    current.registerTable(z8_object_new_instance("CurrentLive"w));
    current.registerTable(z8_object_new_instance("NewTable"w));
    current.registerRequest(z8_object_new_instance("LiveRequest"w));
    current.registerRequest(z8_object_new_instance("NewRequest"w));

    db.execute(`CREATE FUNCTION cleanup.reject_retired_table() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF OLD."Name" = 'RetiredRecords' THEN
                IF EXISTS (SELECT 1 FROM cleanup."SystemFields" WHERE "Table" = OLD."RecordId") OR
                   EXISTS (SELECT 1 FROM cleanup."SystemRoleTableAccess" WHERE "Table" = OLD."RecordId") THEN
                    RAISE EXCEPTION 'obsolete table deleted before dependent rows';
                END IF;
                RAISE EXCEPTION 'forced registry cleanup failure';
            END IF;
            RETURN OLD;
        END; $$`);
    db.execute(`CREATE TRIGGER reject_retired_table BEFORE DELETE ON cleanup."SystemTables"
                FOR EACH ROW EXECUTE FUNCTION cleanup.reject_retired_table()`);
    bool failed;
    try { z8_postgres_reconcile_registered(db, schema, current, frameworkTables()); }
    catch (Z8PostgresException error) {
        if (!error.msg.canFind("forced registry cleanup failure")) throw error;
        failed = true;
    }
    assert(failed && !db.inTransaction());
    assert(snapshot(metadata ~ related) == originalRows, "failed cleanup must restore complete metadata and permissions");
    assert(value(`SELECT to_regclass('cleanup."NewRecords"') IS NULL`) == "t");
    assert(value(`SELECT count(*) FROM information_schema.columns WHERE table_schema = 'cleanup'
                  AND table_name = 'LiveRecords' AND column_name = 'Added'`) == "0");
    db.execute(`DROP TRIGGER reject_retired_table ON cleanup."SystemTables"`);
    writeln("Rollback verified after dependent rows were deleted, including new DDL and metadata");

    void checkReferences() {
        foreach (child, reference; ["SystemFields": "Table", "SystemRoleTableAccess": "Table",
                                    "SystemRoleFieldAccess": "Field", "SystemRoleRequestAccess": "Request"]) {
            assert(value(`SELECT count(*) FROM cleanup."` ~ child ~ `" AS child LEFT JOIN cleanup."System` ~
                reference ~ `s" AS parent ON child."` ~ reference ~ `" = parent."RecordId" WHERE parent."RecordId" IS NULL`) == "0", child);
            if (child != "SystemFields")
                assert(value(`SELECT count(*) FROM cleanup."` ~ child ~ `" AS child LEFT JOIN cleanup."SystemRoles"
                    AS role ON child."Role" = role."RecordId" WHERE role."RecordId" IS NULL`) == "0", child);
        }
    }
    void checkPhysicalData() {
        assert(value(`SELECT "Retained Data" FROM cleanup."RetiredRecords" WHERE "RecordId" =
            '00000000-0000-0000-0000-000000000201'`) == "preserve retired table");
        assert(value(`SELECT "Keep" || '/' || "Obsolete" FROM cleanup."LiveRecords" WHERE "RecordId" =
            '00000000-0000-0000-0000-000000000202'`) == "preserve live table/preserve old column");
    }
    z8_postgres_reconcile_registered(db, schema, current, frameworkTables());
    assert(value(`SELECT count(*) FROM cleanup."SystemTables" WHERE "RecordId" = $1::uuid`, [retired]) == "0");
    assert(value(`SELECT count(*) FROM cleanup."SystemFields" WHERE "Table" = $1::uuid OR "RecordId" = $2::uuid`, [retired, obsolete]) == "0");
    assert(value(`SELECT count(*) FROM cleanup."SystemRequests" WHERE "RecordId" = $1::uuid`, [retiredRequest]) == "0");
    assert(value(`SELECT "Class" FROM cleanup."SystemTables" WHERE "RecordId" = $1::uuid`, [live]) == "CurrentLive");
    assert(value(`SELECT count(*) FROM cleanup."SystemFields" WHERE "Table" = $1::uuid AND "Name" = 'Added'`, [live]) == "1");
    assert(value(`SELECT count(*) FROM cleanup."SystemRoleRequestAccess" WHERE "Request" = $1::uuid`, [key("NewRequest"w)]) == roleCount);
    assert(retainedGrants() == grants && snapshot(deferred) == deferredRows);
    assert(snapshot(metadata, sentinelFilter) == sentinels);
    checkReferences();
    checkPhysicalData();

    auto reconciled = snapshot(metadata ~ related);
    assert(z8_postgres_reconcile_registered(db, schema, current, frameworkTables()).length == 0);
    assert(snapshot(metadata ~ related) == reconciled, "repeating reconciliation must be idempotent");
    writeln("Stale fields, tables, requests and role grants removed for ", roleCount,
        " roles; current grants, data, entry and job records preserved");

    z8_postgres_reconcile_registered(db, schema, empty, frameworkTables());
    assert(snapshot(metadata) == sentinels && snapshot(deferred) == deferredRows);
    checkReferences();
    checkPhysicalData();
    writeln("Empty registry reconciled with all six sentinel rows and physical data intact");
}
''', encoding="utf-8")
    executable = temp / ("registry-cleanup.exe" if os.name == "nt" else "registry-cleanup")
    postgres_source = ROOT / "postgres/source"
    args = ["-I" + str(generated), "-I" + str(postgres_source), *import_args(),
            *map(str, sorted(generated.rglob("*.d"))), *map(str, sorted(postgres_source.rglob("*.d"))),
            str(harness), str(runtime), "-of=" + str(executable)]
    args += [str(bin_dir.parent / "lib/libpq.lib")] if os.name == "nt" else ["-L-lpq"]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    return executable


if len(sys.argv) > 2:
    raise SystemExit(__doc__)
bin_dir = postgres_bin(sys.argv[1] if len(sys.argv) == 2 else None)
with tempfile.TemporaryDirectory() as directory, runtime_library() as runtime:
    temp = Path(directory)
    executable = build_fixture(temp, runtime, bin_dir)
    with temporary_postgres(bin_dir) as (connection, env):
        subprocess.run([str(executable), connection], cwd=temp, env=env, check=True)
