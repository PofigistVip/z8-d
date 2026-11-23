"""Exercise headless LibreOffice conversion via the BL FileConverter API.

Usage: python tests/file_converter_office.py <original-z8-root> <libreoffice-home>
"""
from pathlib import Path
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib
from runtime_support import import_args, runtime_library

if len(sys.argv) != 3:
    raise SystemExit("Usage: python tests/file_converter_office.py <original-z8-root> <libreoffice-home>")
root = Path(__file__).resolve().parents[1]
language = Path(sys.argv[1]).resolve() / "org.zenframework.z8.lang/src/bl"
office = Path(sys.argv[2]).resolve()
compiler = root / ("z8d.exe" if os.name == "nt" else "z8d")
if not language.is_dir() or not (office / "program" / ("soffice.com" if os.name == "nt" else "soffice")).is_file():
    raise SystemExit("Original BL library or LibreOffice executable not found")

with tempfile.TemporaryDirectory(prefix="z8 office ") as directory, runtime_library() as runtime:
    temp = Path(directory)
    source, generated = temp / "bl", temp / "generated"
    shutil.copytree(language, source)
    (source / "OfficeProbe.bl").write_text('''
import org.zenframework.z8.base.file.FileConverter;
public class OfficeProbe {
    public static file convert(file source, file target) { return FileConverter.convert(source, target); }
    public static file convertWithOptions(file source, file target, string[string] options) { return FileConverter.convert(source, target, options); }
    public static file convertBinary(binary source, string extension, file target) { return FileConverter.convert(source, extension, target); }
    public static file convertUnknown(binary source, file target) { return FileConverter.convert(source, target); }
    public static file convertUnknownWithOptions(binary source, file target, string[string] options) {
        return FileConverter.convert(source, target, options);
    }
    public static file convertBinaryWithOptions(binary source, string extension, file target, string[string] options) {
        return FileConverter.convert(source, extension, target, options);
    }
}
''', encoding="utf-8")
    subprocess.run([str(compiler), "project", str(source), str(generated)], check=True)
    (temp / "source.txt").write_text("Hello from Z8. Привет!", encoding="utf-8")
    reset_sources = {
        "original.rtf": rb"{\rtf1\ansi Original document from Z8}",
        "replacement.rtf": rb"{\rtf1\ansi Replacement document from Z8}",
    }
    for name, contents in reset_sources.items():
        (temp / name).write_bytes(contents)
    (temp / "message.eml").write_bytes(
        b'From: sender@example.com\r\nSubject: =?UTF-8?B?0J/RgNC40LLQtdGC?=\r\n'
        b'MIME-Version: 1.0\r\nContent-Type: multipart/alternative; boundary="part"\r\n\r\n'
        b'--part\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<b>HTML fallback</b>\r\n'
        b'--part\r\nContent-Type: text/plain; charset=windows-1251\r\n'
        b'Content-Transfer-Encoding: quoted-printable\r\n\r\n=C4=EE=E1=F0=FB=E9 =E4=E5=ED=FC\r\n'
        b'--part--\r\n')
    (temp / "single.eml").write_bytes(
        b'From: plain@example.com\nSubject: =?UTF-8?Q?Hello?=\n =?UTF-8?Q?_world?=\n'
        b'Content-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n'
        b'0J/RgNC40LLQtdGC\n')
    def png_chunk(kind, contents):
        return struct.pack("!I", len(contents)) + kind + contents + struct.pack("!I", zlib.crc32(kind + contents) & 0xffffffff)
    pixels = b"\0" + b"\xff\0\0" * 2 + b"\0" + b"\0\xff\0" * 2
    png = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack("!IIBBBBB", 2, 2, 8, 2, 0, 0, 0)) +
           png_chunk(b"IDAT", zlib.compress(pixels)) + png_chunk(b"IEND", b""))
    (temp / "image.png").write_bytes(png)
    # Keep the header readable but corrupt the compressed pixels; LibreOffice
    # may otherwise report success and emit a blank PDF.
    (temp / "invalid.png").write_bytes(png[:-16] + b"\0" * 16)
    harness = temp / "main.d"
    harness.write_text('''
import z8.runtime;
import z8gen.OfficeProbe;
import std.conv : to;
import std.file : copy, read;
import std.path : buildPath;
import std.algorithm.searching : canFind;
import std.array : replicate;
import core.thread : Thread;

alias Probe = Z8p_4F666669636550726F6265;

void checkBinaryReset(string directory) {
    auto first = cast(ubyte[]) read(buildPath(directory, "original.rtf"));
    auto second = cast(ubyte[]) read(buildPath(directory, "replacement.rtf"));
    auto cachedPath = buildPath(directory, "result", "cached.docx");
    auto cached = z8_file_from_path(cachedPath.to!wstring);
    auto emptyOptions = new Z8StringMap();
    assert(z8_file_exists(Probe.m_convertUnknownWithOptions(new Z8Binary(first.dup), cached, emptyOptions)));
    auto original = cast(ubyte[]) read(cachedPath);
    copy(cachedPath, buildPath(directory, "result", "cached-original.docx"));

    auto noReset = new Z8StringMap();
    noReset.z8_add("reset"w, "false"w);
    auto absentReset = new Z8StringMap();
    absentReset.z8_add("unrelated"w, "ignored"w);
    auto emptyReset = new Z8StringMap();
    emptyReset.z8_add("reset"w, ""w);
    foreach (state, parameters; ["reset=false": noReset, "reset absent": absentReset,
            "reset empty": emptyReset, "empty map": emptyOptions, "null map": null]) {
        auto source = new Z8Binary(second.dup);
        assert(z8_file_exists(Probe.m_convertUnknownWithOptions(source, cached, parameters)));
        assert(cast(ubyte[]) read(cachedPath) == original, state ~ " replaced the cached DOCX");
        assert(source.data == second, state ~ " changed the source bytes");
    }

    auto reset = new Z8StringMap();
    reset.z8_add("reset"w, "true"w);
    auto source = new Z8Binary(second.dup);
    assert(z8_file_exists(Probe.m_convertUnknownWithOptions(source, cached, reset)));
    assert(cast(ubyte[]) read(cachedPath) != original, "reset=true kept the cached DOCX");
    assert(source.data == second);

    auto explicitPath = buildPath(directory, "result", "explicit-reset.docx");
    copy(buildPath(directory, "result", "cached-original.docx"), explicitPath);
    auto explicitTarget = z8_file_from_path(explicitPath.to!wstring);
    auto explicitSource = new Z8Binary(second.dup);
    assert(z8_file_exists(Probe.m_convertBinaryWithOptions(explicitSource, "rtf"w, explicitTarget, reset)));
    assert(cast(ubyte[]) read(explicitPath) != original);
    assert(explicitSource.data == second);
}

void main(string[] args) {
    alias P = Probe;
    z8_server_config_replace(["office.home"w: args[2].to!wstring]);
    auto input = z8_file_from_path(buildPath(args[1], "source.txt").to!wstring);
    auto document = z8_file_from_path(buildPath(args[1], "result", "документ.docx").to!wstring);
    auto output = P.m_convert(input, document);
    assert(z8_file_exists(output) && z8_optional_require(output.size) > 100);
    auto pdf = z8_file_from_path(buildPath(args[1], "result", "report.pdf").to!wstring);
    assert(z8_file_exists(P.m_convert(document, pdf)));
    auto email = z8_file_from_path(buildPath(args[1], "message.eml").to!wstring);
    auto emailText = z8_email_message_text(z8_file_to_binary(email));
    assert(emailText.canFind("Привет"w) && emailText.canFind("sender@example.com"w));
    assert(emailText.canFind("Добрый день"w) && !emailText.canFind("HTML fallback"w));
    auto single = z8_file_from_path(buildPath(args[1], "single.eml").to!wstring);
    auto singleText = z8_email_message_text(z8_file_to_binary(single));
    assert(singleText.canFind("Hello world"w) && singleText.canFind("Привет"w));
    auto longHtml = "From: x@example.com\\r\\nSubject: HTML\\r\\nContent-Type: text/html; charset=UTF-8\\r\\n\\r\\n"w ~ replicate("<"w, 100_000);
    auto longResult = z8_email_message_text(z8_binary_from_string(longHtml));
    assert(longResult.length > 100_000 && longResult.canFind("<<<<"w));
    bool invalidEmail;
    try { z8_email_message_text(z8_binary_from_string("not an email"w)); } catch (Exception) { invalidEmail = true; }
    assert(invalidEmail);
    auto emailPdf = z8_file_from_path(buildPath(args[1], "result", "email.pdf").to!wstring);
    assert(z8_file_exists(P.m_convert(email, emailPdf)));
    auto archive = z8_file_from_path(buildPath(args[1], "result", "archive.pdf").to!wstring);
    auto pdfOptions = new Z8StringMap(); pdfOptions.z8_add("format"w, "PDF/A-1b"w);
    assert(z8_file_exists(P.m_convertWithOptions(document, archive, pdfOptions)));
    auto binaryOutput = z8_file_from_path(buildPath(args[1], "result", "binary.odt").to!wstring);
    auto rtf = z8_binary_from_string(`{\\rtf1\\ansi Z8 binary}`w);
    assert(z8_file_exists(P.m_convertBinary(rtf, "rtf"w, binaryOutput)));
    auto inferred = z8_file_from_path(buildPath(args[1], "result", "inferred.odt").to!wstring);
    assert(z8_file_exists(P.m_convertUnknown(z8_file_to_binary(document), inferred)));
    checkBinaryReset(args[1]);
    auto image = z8_file_from_path(buildPath(args[1], "image.png").to!wstring);
    auto imagePdf = z8_file_from_path(buildPath(args[1], "result", "image.pdf").to!wstring);
    assert(z8_file_exists(P.m_convert(image, imagePdf)));
    auto threadedPdf = z8_file_from_path(buildPath(args[1], "result", "threaded.pdf").to!wstring);
    auto worker = new Thread({ P.m_convert(input, threadedPdf); });
    worker.start(); worker.join();
    assert(z8_file_exists(threadedPdf));
    auto imageArchive = z8_file_from_path(buildPath(args[1], "result", "image-archive.pdf").to!wstring);
    assert(z8_file_exists(P.m_convertWithOptions(image, imageArchive, pdfOptions)));
    auto invalidImage = z8_file_from_path(buildPath(args[1], "invalid.png").to!wstring);
    auto invalidPdf = z8_file_from_path(buildPath(args[1], "result", "invalid.pdf").to!wstring);
    bool invalidFailed;
    try { P.m_convert(invalidImage, invalidPdf); } catch (Exception) { invalidFailed = true; }
    assert(invalidFailed && !z8_file_exists(invalidPdf));
    auto unsupported = z8_file_from_path(buildPath(args[1], "result", "unsupported.pdf").to!wstring);
    auto unsupportedOptions = new Z8StringMap(); unsupportedOptions.z8_add("format"w, "PDF/X-3:2002"w);
    bool unsupportedFailed;
    try { P.m_convertWithOptions(document, unsupported, unsupportedOptions); } catch (Exception) { unsupportedFailed = true; }
    assert(unsupportedFailed && !z8_file_exists(unsupported));
    // A failed reset must not replace an already generated document.
    z8_server_config_replace(["office.home"w: buildPath(args[1], "missing").to!wstring]);
    auto options = new Z8StringMap(); options.z8_add("reset"w, "true"w);
    bool failed;
    try { P.m_convertWithOptions(input, document, options); } catch (Exception) { failed = true; }
    assert(failed && z8_file_exists(document));
}
''', encoding="utf-8")
    executable = temp / ("office.exe" if os.name == "nt" else "office")
    args = ["-I" + str(generated), *import_args(), *map(str, generated.rglob("*.d")), str(harness), str(runtime), "-of=" + str(executable)]
    response = temp / "dmd.rsp"
    response.write_text("\n".join('"' + arg.replace('\\', '/') + '"' for arg in args), encoding="utf-8")
    subprocess.run(["dmd", "@" + str(response)], cwd=temp, check=True)
    subprocess.run([str(executable), str(temp), str(office)], cwd=temp, check=True, timeout=90)
    with zipfile.ZipFile(temp / "result" / "документ.docx") as document:
        assert b"Hello from Z8" in document.read("word/document.xml")
    assert (temp / "result" / "report.pdf").read_bytes().startswith(b"%PDF-")
    assert (temp / "result" / "email.pdf").read_bytes().startswith(b"%PDF-")
    archive = (temp / "result" / "archive.pdf").read_bytes()
    assert archive.startswith(b"%PDF-") and b"pdfaid:part" in archive
    with zipfile.ZipFile(temp / "result" / "binary.odt") as document:
        assert b"Z8 binary" in document.read("content.xml")
    with zipfile.ZipFile(temp / "result" / "inferred.odt") as document:
        assert b"Hello from Z8" in document.read("content.xml")
    for name, expected, unexpected in [
        ("cached-original.docx", b"Original document from Z8", b"Replacement document from Z8"),
        ("cached.docx", b"Replacement document from Z8", b"Original document from Z8"),
        ("explicit-reset.docx", b"Replacement document from Z8", b"Original document from Z8"),
    ]:
        with zipfile.ZipFile(temp / "result" / name) as document:
            xml = document.read("word/document.xml")
            assert expected in xml and unexpected not in xml, name
    for name, contents in reset_sources.items():
        assert (temp / name).read_bytes() == contents, name
    image_pdf = (temp / "result" / "image.pdf").read_bytes()
    assert image_pdf.startswith(b"%PDF-") and b"/Subtype/Image" in image_pdf
    image_archive = (temp / "result" / "image-archive.pdf").read_bytes()
    assert b"pdfaid:part" in image_archive and b"/Subtype/Image" in image_archive
print("FileConverter office and PDF conversion passed")
