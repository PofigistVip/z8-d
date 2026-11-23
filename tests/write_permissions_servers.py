"""Run isolated Java and D template servers for the write-permission comparison."""

import argparse
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
from zipfile import ZipFile

from postgres_support import postgres_bin as find_postgres_bin, temporary_postgres


HOST = "127.0.0.1"
SCHEMA = "public"
ADMIN = "00000000-0000-0000-0000-000000000002"
FLAGS = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0

# The template's schema hooks configure request permissions and entry assignments.
JAVA_INITIALIZER = """import org.zenframework.z8.auth.AuthorityCenter;
import org.zenframework.z8.server.config.ServerConfig;
import org.zenframework.z8.server.db.ConnectionManager;
import org.zenframework.z8.server.db.generator.Generator;
import org.zenframework.z8.server.db.generator.ILogger;
import org.zenframework.z8.server.engine.ApplicationServer;
import org.zenframework.z8.server.engine.EventsLevel;
import org.zenframework.z8.server.engine.Rmi;
import org.zenframework.z8.server.engine.Session;
import org.zenframework.z8.server.request.Request;
import org.zenframework.z8.template.SchemaGenerator;

public class InitializeWritePermissionsTemplate {
    public static void main(String[] args) {
        try {
            ServerConfig.load(args[0]);
            Rmi.register(new ApplicationServer());
            new AuthorityCenter().start();
            ApplicationServer.setRequest(new Request(new Session("public")));
            ApplicationServer.setEventsLevel(EventsLevel.SYSTEM);
            SchemaGenerator generator = new SchemaGenerator.CLASS<SchemaGenerator>(null).get();
            generator.z8_beforeStart();
            new Generator(ApplicationServer.getDatabase(), new ILogger() {
                public void info(String msg) { System.out.println(msg); }
                public void warning(String msg) { System.out.println(msg); }
                public void error(Throwable failure) { throw new RuntimeException(failure); }
                public void error(Throwable failure, String msg) { throw new RuntimeException(msg, failure); }
                public void progress(int percentDone) {}
            }).run();
            generator.z8_afterFinish();
            ConnectionManager.release();
        } catch (Throwable failure) {
            failure.printStackTrace();
            System.exit(1);
        }
        System.exit(0);
    }
}
"""


@dataclass(frozen=True)
class TemplateServer:
    label: str
    host: str
    port: int
    connection: str
    schema: str
    env: dict
    log_path: Path
    artifact_path: Path
    artifact_sha256: str
    runtime_version: str
    postgres_version: str

    @property
    def base_url(self):
        return f"http://{self.host}:{self.port}"

    @property
    def artifact(self):
        return {"path": str(self.artifact_path), "sha256": self.artifact_sha256,
                "runtime": self.runtime_version, "postgresql": self.postgres_version}


def _free_ports(count):
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(count)]
        for listener in sockets:
            listener.bind((HOST, 0))
        return [listener.getsockname()[1] for listener in sockets]


def _properties(db_port, database, web_port, application_port, authority_port, web_rmi_port):
    return f"""application.database.connection=jdbc:postgresql://{HOST}:{db_port}/{database}
application.database.schema={SCHEMA}
application.database.user=postgres
application.database.password=
application.database.driver=org.postgresql.Driver
application.database.charset=UTF-8
application.name=Z8 Write Permissions Test
application.language=ru
application.multitenancy=false
application.working.path=work
web.server.http.host={HOST}
web.server.http.port={web_port}
web.server.scheme=http
web.server.webapp=web
web.client.hashPassword=false
web.server.useContainerSession=false
web.server.startApplicationServer=true
web.server.startAuthorityCenter=true
web.server.startInterconnectionCenter=false
web.server.port={web_rmi_port}
application.server.host={HOST}
application.server.port={application_port}
authority.center.host={HOST}
authority.center.port={authority_port}
monitoring.server.port=0
scheduler.enabled=false
security.log.enabled=false
fts.configuration=russian
"""


def _query(psql, connection, env, statement):
    return subprocess.check_output([str(psql), "-XAt", "-v", "ON_ERROR_STOP=1", "-d", connection, "-c", statement],
                                   env=env, encoding="utf-8", creationflags=FLAGS, timeout=30).strip()


def _sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _log_tail(path):
    with path.open("rb") as stream:
        stream.seek(max(0, path.stat().st_size - 8000))
        return stream.read().decode("utf-8", errors="replace")


def _initialize(command, directory, env, log_path):
    with log_path.open("wb") as output:
        try:
            subprocess.run(command, cwd=directory, env=env, stdout=output, stderr=subprocess.STDOUT,
                           check=True, creationflags=FLAGS, timeout=120)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            raise RuntimeError(f"Template initialization failed\n{_log_tail(log_path)}") from error


def _admin_login(server):
    client = http.client.HTTPConnection(server.host, server.port, timeout=2)
    try:
        client.request("GET", "/request.json?request=login&login=Admin&password=",
                       headers={"User-Agent": "Mozilla/5.0 AppleWebKit/537.36"})
        response = client.getresponse()
        return response.status == 200 and json.loads(response.read()).get("success") is True
    finally:
        client.close()


@contextmanager
def _running(server, command, directory):
    with server.log_path.open("wb") as output:
        process = subprocess.Popen(command, cwd=directory, env=server.env, stdin=subprocess.PIPE,
                                   stdout=output, stderr=subprocess.STDOUT, creationflags=FLAGS)
        try:
            deadline = time.monotonic() + 45
            while process.poll() is None and time.monotonic() < deadline:
                try:
                    if _admin_login(server):
                        break
                except (OSError, http.client.HTTPException, ValueError):
                    pass
                time.sleep(0.25)
            else:
                raise RuntimeError(f"{server.label} failed to become ready ({process.poll()})\n{_log_tail(server.log_path)}")
            yield server
        finally:
            if process.poll() is None:
                try:
                    if server.label == "d":
                        process.communicate(b"\n", timeout=10)
                    else:
                        process.terminate()
                        process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=10)


@contextmanager
def permission_servers(postgres_bin, java_template_zip, java_home, d_template):
    """Yield (java, d) with matching configuration and separate temporary databases."""
    if os.name != "nt":
        raise RuntimeError("The packaged template comparison requires Windows")
    postgres_bin = Path(postgres_bin).resolve()
    java_template_zip = Path(java_template_zip).resolve()
    java_bin = Path(java_home).resolve() / "bin"
    d_build = Path(d_template).resolve() / "build"
    java = java_bin / "java.exe"
    d_exe = d_build / "z8-template.exe"
    if not (d_exe.is_file() and (d_build / "public/index.html").is_file()):
        raise FileNotFoundError(f"Build the D template with its public assets first: {d_build}")

    version_output = subprocess.run([str(java), "-version"], capture_output=True, encoding="utf-8", check=True,
                                    creationflags=FLAGS, timeout=10).stderr
    java_version = next(line for line in version_output.splitlines() if line.startswith(("java version ", "openjdk version ")))
    java_sha, d_sha = _sha256(java_template_zip), _sha256(d_exe)
    psql = postgres_bin / "psql.exe"
    with tempfile.TemporaryDirectory(prefix="z8-write-permissions-") as directory:
        scratch = Path(directory)
        with ZipFile(java_template_zip) as archive:
            archive.extractall(scratch / "java")
        distribution = scratch / "java/z8-template-1.0"
        java_work = distribution / "work"
        for asset in ("fonts", "resources", "reports"):
            if not (distribution / asset).exists():
                shutil.copytree(java_work / asset, distribution / asset)
        d_work = scratch / "d"
        d_work.mkdir()
        boot = distribution / "lib/org.zenframework.z8.boot-1.3.0.jar"
        classpath = os.pathsep.join([str(distribution / "lib/*"), str(scratch)])
        java_args = [str(java), "-Xbootclasspath/p:" + str(boot), "-Dfile.encoding=UTF-8",
                     "-Djava.rmi.server.hostname=" + HOST, "-cp", classpath]
        initializer = scratch / "InitializeWritePermissionsTemplate.java"
        initializer.write_text(JAVA_INITIALIZER, encoding="utf-8")
        subprocess.run([str(java_bin / "javac.exe"), "-cp", classpath, "-d", str(scratch), str(initializer)],
                       check=True, creationflags=FLAGS, timeout=90)

        with temporary_postgres(postgres_bin) as (connection, postgres_env), ExitStack() as stack:
            env = {**postgres_env, "PGCLIENTENCODING": "UTF8"}
            db_port = int(dict(item.split("=", 1) for item in connection.split())["port"])
            postgres_version = _query(psql, connection, env, "SHOW server_version")
            application_port, authority_port, web_rmi_port, java_port, d_port = _free_ports(5)
            servers = []
            for label, work, port, artifact_path, artifact_sha, runtime_version in (
                ("java", java_work, java_port, java_template_zip, java_sha, java_version),
                ("d", d_work, d_port, d_exe, d_sha, "native D template"),
            ):
                database = f"template_{label}"
                _query(psql, connection, env, f"CREATE DATABASE {database}")
                isolated = connection.replace("dbname=postgres", f"dbname={database}")
                config = work / "write-permissions.properties"
                config.write_text(_properties(db_port, database, port, application_port, authority_port, web_rmi_port),
                                  encoding="ascii")
                if label == "java":
                    initialize = [*java_args, initializer.stem, str(config)]
                    start = [*java_args, "org.zenframework.z8.server.engine.ServerMain", "-server", "webserver", "-config", str(config)]
                else:
                    initialize = [str(d_exe), "--initialize", "--config", str(config)]
                    start = [str(d_exe), "--public-dir", str(d_build / "public"), "--config", str(config)]
                _initialize(initialize, work, env, scratch / f"{label}-init.log")
                _query(psql, isolated, env, f'''UPDATE "SystemUsers" SET "Password" = md5('') WHERE "RecordId" = '{ADMIN}' ''')
                endpoint = TemplateServer(label, HOST, port, isolated, SCHEMA, env, scratch / f"{label}.log",
                                          artifact_path, artifact_sha, runtime_version, postgres_version)
                servers.append(stack.enter_context(_running(endpoint, start, work)))
            yield tuple(servers)


def smoke():
    parser = argparse.ArgumentParser(description="Check both write-permission template servers and their databases")
    parser.add_argument("postgres_bin")
    parser.add_argument("java_template_zip")
    parser.add_argument("java_home")
    parser.add_argument("d_template")
    options = parser.parse_args()
    postgres = find_postgres_bin(options.postgres_bin)
    with permission_servers(postgres, options.java_template_zip, options.java_home, options.d_template) as servers:
        for server in servers:
            names = _query(postgres / "psql.exe", server.connection, server.env,
                           "SELECT current_database(), current_schema(), to_regclass('\"Tmp Documents\"') IS NOT NULL")
            assert names == f"template_{server.label}|{server.schema}|t", names
            print(f"{server.label} Admin login and {names}, PostgreSQL {server.postgres_version}, "
                  f"{server.runtime_version}, SHA-256 {server.artifact_sha256}", flush=True)


if __name__ == "__main__":
    smoke()
