"""Compare document write permissions through the Java and D template HTTP endpoints."""

from argparse import ArgumentParser
from dataclasses import dataclass
from hashlib import md5
from http.client import HTTPConnection
from pathlib import Path
import json
import secrets
import shutil
import subprocess
from urllib.parse import urlencode
from uuid import UUID

from postgres_support import postgres_bin
from write_permissions_servers import permission_servers


DOCUMENTS = "org.zenframework.z8.template.view.Documents"
FIRST = "b9700000-0000-0000-0000-000000000001"
SECOND = "b9700000-0000-0000-0000-000000000002"
DESTINATION = "b9700000-0000-0000-0000-000000000003"
STATUS = "ba82da79-e026-4de2-aa41-7c5e0a821320"
ADMIN = "00000000-0000-0000-0000-000000000002"
ZERO = "00000000-0000-0000-0000-000000000000"
ROLLBACK_ERROR = "permission parity controlled rollback"
TABLE_RIGHT = {"create": "Create", "update": "Write", "copy": "Copy", "destroy": "Destroy"}
TABLE_RIGHTS = ("Read", *TABLE_RIGHT.values())


def sql_literal(value):
    return "'" + value.replace("'", "''") + "'"


def sql(server, statement):
    psql = shutil.which("psql", path=server.env["PATH"])
    if not psql:
        raise FileNotFoundError("psql is absent from the PostgreSQL bin directory")
    result = subprocess.run(
        [psql, "-X", "-A", "-q", "-t", "-v", "ON_ERROR_STOP=1", "-d", server.connection],
        input=statement, capture_output=True, encoding="utf-8",
        env={**server.env, "PGCLIENTENCODING": "UTF8"}, timeout=30,
    )
    if result.returncode:
        raise RuntimeError(f"{server.label} fixture SQL failed: {result.stderr.strip()}")
    return result.stdout.strip()


def request(server, **params):
    client = HTTPConnection(server.host, server.port, timeout=30)
    try:
        client.request("GET", "/request.json?" + urlencode(params), headers={
            "User-Agent": "Mozilla/5.0 AppleWebKit/537.36",
        })
        response = client.getresponse()
        raw = response.read().decode("utf-8")
        try:
            body = json.loads(raw)
        except ValueError:
            body = raw
        return {"status": response.status, "body": body}
    finally:
        client.close()


def redact(value, credentials):
    if isinstance(value, dict):
        return {key: "[redacted]" if key.lower() in {"session", "password", "token"}
                else redact(member, credentials) for key, member in value.items()}
    if isinstance(value, list):
        return [redact(member, credentials) for member in value]
    if isinstance(value, str):
        for credential in credentials:
            value = value.replace(credential, "[redacted]")
    return value


def successful(response):
    body = response["body"]
    return 200 <= response["status"] < 300 and isinstance(body, dict) and body.get("success") is True


@dataclass(frozen=True)
class Case:
    action: str
    policy: str = "allow"
    denied_field: str = ""

    @property
    def name(self):
        return f"{self.action}/{self.policy}" + (f"/{self.denied_field}" if self.denied_field else "")

    @property
    def denied_right(self):
        return TABLE_RIGHT[self.action] if self.policy == "table-deny" else ""

    def parameters(self):
        values = {"action": self.action, "fields": json.dumps(["recordId", "name"])}
        if self.action == "create":
            data = [{"recordId": DESTINATION, "name": "Created", "email": "created@example.test"}]
        elif self.action == "update":
            data = [{"recordId": FIRST, "name": "Updated"}]
            if self.denied_field:
                data[0]["email"] = "updated@example.test"
            if self.policy == "rollback":
                data.append({"recordId": SECOND, "name": "Controlled failure"})
        elif self.action == "copy":
            data = [{"recordId": DESTINATION, "name": "Copied"}]
            values["recordId"] = json.dumps([FIRST])
        else:
            data = [FIRST]
        return {**values, "data": json.dumps(data)}


def describe_target(server):
    target = json.loads(sql(server, f"""
        SELECT json_build_object(
            'table', (SELECT "RecordId" FROM "SystemTables" WHERE "Name" = 'Tmp Documents'),
            'request', (SELECT "RecordId" FROM "SystemRequests" WHERE "Class" = {sql_literal(DOCUMENTS)}),
            'columns', (
                SELECT json_object_agg(c.column_name, f."RecordId" ORDER BY c.ordinal_position)
                FROM information_schema.columns c
                LEFT JOIN "SystemFields" f ON f."Name" = c.column_name AND f."Table" =
                    (SELECT "RecordId" FROM "SystemTables" WHERE "Name" = 'Tmp Documents')
                WHERE c.table_schema = {sql_literal(server.schema)} AND c.table_name = 'Tmp Documents'
            )
        );
    """))
    assert target["table"] and target["request"] and target["columns"], (server.label, target)
    assert all(target["columns"].values()), (server.label, target)
    return target


def fixture_id(index):
    return str(UUID(int=(0xB971 << 112) + index))


def configure_role(server, target, case, index, password):
    account = f"Parity{index}"
    role, user, membership, table_acl, request_acl, field_acl = (
        sql_literal(fixture_id(index * 10 + offset)) for offset in range(6)
    )
    table, query = sql_literal(target["table"]), sql_literal(target["request"])
    rights = [str(int(right != case.denied_right)) for right in TABLE_RIGHTS]
    field = target["columns"].get(case.denied_field)
    field_rule = "" if field is None else f"""
        INSERT INTO "SystemRoleFieldAccess" ("RecordId", "Role", "Field", "Read", "Write")
        VALUES ({field_acl}, {role}, {sql_literal(field)}, 1, 0);
    """
    sql(server, f"""
        BEGIN;
        INSERT INTO "SystemRoles" ("RecordId", "Name", "Read", "Write", "Create", "Copy", "Destroy", "Execute")
        VALUES ({role}, {sql_literal(account)}, 1, 1, 1, 1, 1, 1);
        INSERT INTO "SystemUsers" ("RecordId", "Name", "Password", "Change Password")
        VALUES ({user}, {sql_literal(account)}, {sql_literal(md5(password.encode()).hexdigest())}, 0);
        INSERT INTO "SystemUserRoles" ("RecordId", "User", "Role")
        VALUES ({membership}, {user}, {role});
        INSERT INTO "SystemRoleTableAccess" ("RecordId", "Role", "Table", "Read", "Create", "Write", "Copy", "Destroy")
        VALUES ({table_acl}, {role}, {table}, {", ".join(rights)});
        INSERT INTO "SystemRoleRequestAccess" ("RecordId", "Role", "Request", "Execute")
        VALUES ({request_acl}, {role}, {query}, 1);
        {field_rule}
        COMMIT;
    """)
    return account


def seed_documents(server):
    sql(server, f"""
        BEGIN;
        DELETE FROM "Tmp History" WHERE "RecordId" <> '{ZERO}';
        DELETE FROM "Tmp Documents" WHERE "RecordId" <> '{ZERO}';
        INSERT INTO "Tmp Documents" ("RecordId", "Name", "Email", "Status", "User") VALUES
            ('{FIRST}', 'Source', 'source@example.test', '{STATUS}', '{ADMIN}'),
            ('{SECOND}', 'Second', 'second@example.test', '{STATUS}', '{ADMIN}');
        COMMIT;
    """)


def snapshot(server):
    return json.loads(sql(server, f"""
        SELECT json_build_object(
            'documents', (SELECT COALESCE(jsonb_agg(to_jsonb(d) ORDER BY "RecordId"), '[]'::jsonb)
                          FROM "Tmp Documents" d WHERE "RecordId" <> '{ZERO}'),
            'history', (SELECT COALESCE(jsonb_agg(to_jsonb(h) ORDER BY "RecordId"), '[]'::jsonb)
                        FROM "Tmp History" h WHERE "RecordId" <> '{ZERO}')
        );
    """))


def install_rollback_witness(server):
    sql(server, f"""
        CREATE SEQUENCE parity_updates;
        CREATE FUNCTION parity_reject_second() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF NEW."Name" = 'Updated' AND NEW."RecordId" = '{FIRST}' THEN
                PERFORM nextval('parity_updates');
            ELSIF NEW."Name" = 'Controlled failure' AND NEW."RecordId" = '{SECOND}' THEN
                IF EXISTS (SELECT 1 FROM "Tmp Documents"
                           WHERE "RecordId" = '{FIRST}' AND "Name" = 'Updated') THEN
                    PERFORM nextval('parity_updates');
                    RAISE EXCEPTION '{ROLLBACK_ERROR}';
                END IF;
                RAISE EXCEPTION 'permission parity first update was not visible';
            END IF;
            RETURN NEW;
        END;
        $$;
        CREATE TRIGGER parity_reject_second BEFORE UPDATE ON "Tmp Documents"
        FOR EACH ROW EXECUTE FUNCTION parity_reject_second();
    """)


def committed_change(case, after):
    rows = {row["RecordId"]: row for row in after["documents"]}
    if case.action == "create":
        row = rows.get(DESTINATION, {})
        return row.get("Name") == "Created" and row.get("Email") == "created@example.test"
    if case.action == "update":
        row = rows.get(FIRST, {})
        expected_email = "updated@example.test" if case.denied_field else "source@example.test"
        return row.get("Name") == "Updated" and row.get("Email") == expected_email
    if case.action == "copy":
        row = rows.get(DESTINATION, {})
        return row.get("Name") == "Copied" and row.get("Email") == "source@example.test"
    return FIRST not in rows and SECOND in rows


def run_case(server, target, case, index, password):
    seed_documents(server)
    account = configure_role(server, target, case, index, password)
    login = request(server, request="login", login=account, password=password)
    assert successful(login) and login["body"].get("session"), (
        server.label, case.name, "login failed", redact(login, (password,))
    )
    session = login["body"]["session"]
    credentials = (session, password)
    control = request(server, request=DOCUMENTS, session=session, action="read",
                      fields=json.dumps(["recordId", "name"]), recordId=json.dumps([FIRST]))
    assert successful(control) and any(
        str(row.get("recordId", "")).lower() == FIRST
        for row in control["body"].get("data", [])
    ), (server.label, case.name, "read control failed", redact(control, credentials))
    before = snapshot(server)
    if case.policy == "rollback":
        install_rollback_witness(server)
    params = case.parameters()
    response = request(server, request=DOCUMENTS, session=session, **params)
    after = snapshot(server)
    evidence = {
        "inputs": {key: value if key == "action" else json.loads(value) for key, value in params.items()},
        "rights": {"table": {right: right != case.denied_right for right in TABLE_RIGHTS},
                   "requestExecute": True, "fieldWriteDenied": case.denied_field or None},
        "response": redact(response, credentials),
        "before": before,
        "after": after,
        "outcome": {"success": successful(response), "unchanged": before == after,
                    "committedExpectedChange": committed_change(case, after)},
    }
    if case.policy == "rollback":
        witness = int(sql(server, "SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM parity_updates;"))
        evidence["outcome"]["rollbackWitness"] = witness
        evidence["rollbackMarker"] = ROLLBACK_ERROR
    return evidence


def run_matrix(servers):
    subjects = [describe_target(server) for server in servers]
    columns = list(subjects[0]["columns"])
    assert set(columns) == set(subjects[1]["columns"]), subjects
    cases = [Case(action, policy) for action in TABLE_RIGHT for policy in ("allow", "table-deny")]
    cases.extend(Case(action, "field-deny", "Email") for action in ("create", "update"))
    # Every ACL is denied in isolation. Copy submits only its destination ID and name.
    cases.extend(Case("copy", "field-deny", column) for column in columns)
    cases.append(Case("update", "rollback"))
    passwords = [secrets.token_urlsafe(20) for _ in cases]
    report = {
        "request": DOCUMENTS,
        "copyPhysicalColumns": columns,
        "variants": {
            server.label: {
                "artifact": server.artifact,
                "postgresql": sql(server, "SELECT version();"),
                "schemaVersion": sql(server, """
                    SELECT convert_from("Value", 'UTF8') FROM "SystemSettings"
                    WHERE "Name" = 'system.version';
                """),
                "target": target,
                "cases": {},
            }
            for server, target in zip(servers, subjects)
        },
    }
    for index, (case, password) in enumerate(zip(cases, passwords), 1):
        for server, target in zip(servers, subjects):
            report["variants"][server.label]["cases"][case.name] = run_case(
                server, target, case, index, password
            )
    return report


def business_snapshot(state):
    return {
        table: [{field: value for field, value in row.items() if field not in {"CreatedAt", "ModifiedAt"}}
                for row in rows]
        for table, rows in state.items()
    }


def validate_controls(report):
    allowed = {f"{action}/allow" for action in TABLE_RIGHT} | {"create/field-deny/Email"}
    variants = report["variants"]
    java, d = variants["java"]["cases"], variants["d"]["cases"]
    for name in java:
        for label, case in (("java", java[name]), ("d", d[name])):
            body, outcome = case["response"]["body"], case["outcome"]
            context = (label, name, case["response"], outcome)
            assert isinstance(body, dict) and body.get("success") is (name in allowed), context
            if name in allowed:
                assert outcome["success"] and outcome["committedExpectedChange"] and not outcome["unchanged"], context
            else:
                assert outcome["unchanged"], context
            if name == "update/rollback":
                assert outcome["rollbackWitness"] == 2, context

        reference, candidate = java[name], d[name]
        assert reference["response"]["status"] == candidate["response"]["status"], name
        assert reference["response"]["body"].get("data") == candidate["response"]["body"].get("data"), name
        assert reference["outcome"] == candidate["outcome"], name
        assert reference["before"] == candidate["before"], name
        assert business_snapshot(reference["after"]) == business_snapshot(candidate["after"]), name


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--postgres-bin", type=Path)
    parser.add_argument("--java-template-zip", type=Path, required=True)
    parser.add_argument("--java-home", type=Path, required=True)
    parser.add_argument("--d-template", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    options = parser.parse_args()
    with permission_servers(postgres_bin(options.postgres_bin), options.java_template_zip.resolve(),
                            options.java_home.resolve(), options.d_template.resolve()) as servers:
        report = run_matrix(servers)
    options.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    validate_controls(report)
    print(f"Compared {len(report['variants']['java']['cases'])} cases per variant: {options.output}")


if __name__ == "__main__":
    main()
