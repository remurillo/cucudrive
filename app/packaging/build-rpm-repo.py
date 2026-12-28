#!/usr/bin/env python3
"""Genera metadatos RPM-MD estándar (repodata/repomd.xml, primary, filelists, other)
para un directorio de paquetes .rpm usando únicamente `rpm` + biblioteca estándar de Python.

Uso: build-rpm-repo.py <directorio_rpm>
"""
import gzip
import hashlib
import pathlib
import stat
import subprocess
import sys
import time
import xml.etree.ElementTree as ET


NS_COMMON = "http://linux.duke.edu/metadata/common"
NS_RPM = "http://linux.duke.edu/metadata/rpm"
NS_FILELISTS = "http://linux.duke.edu/metadata/filelists"
NS_OTHER = "http://linux.duke.edu/metadata/other"
NS_REPO = "http://linux.duke.edu/metadata/repo"

ET.register_namespace("rpm", NS_RPM)


def rpm_query(rpm_path: pathlib.Path, qf: str) -> str:
    res = subprocess.run(
        ["rpm", "-qp", "--nosignature", "--qf", qf, str(rpm_path)],
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout


def parse_flags(flag_int: int) -> str | None:
    cmp_bits = flag_int & 0x0E
    return {
        0x02: "LT",
        0x04: "GT",
        0x08: "EQ",
        0x0A: "LE",
        0x0C: "GE",
    }.get(cmp_bits)


def split_evr(evr: str) -> tuple[str, str, str | None]:
    epoch = "0"
    rest = evr
    if ":" in rest:
        epoch, rest = rest.split(":", 1)
    if "-" in rest:
        ver, rel = rest.split("-", 1)
        return epoch, ver, rel
    return epoch, rest, None


def query_deps(rpm_path: pathlib.Path, name_tag: str, flags_tag: str, ver_tag: str) -> list[dict]:
    qf = f"[%{{{name_tag}}}\\t%{{{flags_tag}:depflags}}\\t%{{{flags_tag}}}\\t%{{{ver_tag}}}\\n]"
    raw = rpm_query(rpm_path, qf)
    deps: list[dict] = []
    seen = set()
    for line in raw.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 4:
            continue
        name, _sym, fnum_s, ver = parts
        if not name or name.startswith("rpmlib("):
            continue
        try:
            fnum = int(fnum_s)
        except ValueError:
            fnum = 0
        key = (name, fnum & 0x0E, ver)
        if key in seen:
            continue
        seen.add(key)
        entry = {"name": name}
        fl = parse_flags(fnum)
        if fl and ver:
            ep, v, r = split_evr(ver)
            entry["flags"] = fl
            entry["epoch"] = ep
            entry["ver"] = v
            if r is not None:
                entry["rel"] = r
        deps.append(entry)
    return deps


def query_files(rpm_path: pathlib.Path) -> list[tuple[str, bool]]:
    qf = "[%{FILENAMES}\\t%{FILEMODES}\\n]"
    raw = rpm_query(rpm_path, qf)
    out: list[tuple[str, bool]] = []
    for line in raw.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) != 2:
            continue
        fname, mode_s = parts
        try:
            is_dir = stat.S_ISDIR(int(mode_s))
        except ValueError:
            is_dir = False
        out.append((fname, is_dir))
    return out


def compute_header_range(rpm_path: pathlib.Path) -> tuple[int, int]:
    """Calcula el rango de bytes [start, end] de la cabecera principal RPM."""
    data = rpm_path.read_bytes()
    if len(data) < 112 or data[:4] != b"\xed\xab\xee\xdb":
        return 0, 0

    def header_len(offset: int) -> int:
        if offset + 16 > len(data) or data[offset : offset + 3] != b"\x8e\xad\xe8":
            return 0
        nindex = int.from_bytes(data[offset + 8 : offset + 12], "big")
        hsize = int.from_bytes(data[offset + 12 : offset + 16], "big")
        return 16 + nindex * 16 + hsize

    sig_len = header_len(96)
    if sig_len == 0:
        return 0, 0
    pad = (8 - (sig_len % 8)) % 8
    hdr_start = 96 + sig_len + pad
    hdr_len = header_len(hdr_start)
    return hdr_start, hdr_start + hdr_len


def append_dep_section(fmt_el: ET.Element, tag: str, deps: list[dict]) -> None:
    if not deps:
        return
    sec = ET.SubElement(fmt_el, f"{{{NS_RPM}}}{tag}")
    for d in deps:
        attrs = {"name": d["name"]}
        for k in ("flags", "epoch", "ver", "rel"):
            if k in d:
                attrs[k] = d[k]
        ET.SubElement(sec, f"{{{NS_RPM}}}entry", attrs)


def write_xml_gz(repodata_dir: pathlib.Path, name: str, root: ET.Element, default_ns: str) -> dict:
    ET.register_namespace("", default_ns)
    ET.register_namespace("rpm", NS_RPM)
    xml_bytes = b'<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="utf-8")
    open_sha = hashlib.sha256(xml_bytes).hexdigest()
    open_size = len(xml_bytes)

    gz_bytes = gzip.compress(xml_bytes, compresslevel=9, mtime=0)
    gz_sha = hashlib.sha256(gz_bytes).hexdigest()
    gz_size = len(gz_bytes)

    filename = f"{gz_sha}-{name}.xml.gz"
    out_path = repodata_dir / filename
    out_path.write_bytes(gz_bytes)
    ts = int(out_path.stat().st_mtime)
    return {
        "type": name,
        "href": f"repodata/{filename}",
        "checksum": gz_sha,
        "open_checksum": open_sha,
        "size": gz_size,
        "open_size": open_size,
        "timestamp": ts,
    }


def build_repo(repo_dir: pathlib.Path) -> None:
    rpms = sorted(
        p for p in repo_dir.iterdir()
        if p.is_file() and not p.is_symlink() and p.name.endswith(".rpm")
    )
    repodata_dir = repo_dir / "repodata"
    if repodata_dir.exists():
        for old in repodata_dir.iterdir():
            if old.is_file():
                old.unlink()
    repodata_dir.mkdir(parents=True, exist_ok=True)

    primary_root = ET.Element(f"{{{NS_COMMON}}}metadata", {"packages": str(len(rpms))})
    filelists_root = ET.Element(f"{{{NS_FILELISTS}}}filelists", {"packages": str(len(rpms))})
    other_root = ET.Element(f"{{{NS_OTHER}}}otherdata", {"packages": str(len(rpms))})

    scalar_qf = "\x1f".join([
        "%{NAME}",
        "%{ARCH}",
        "%{EPOCH}",
        "%{VERSION}",
        "%{RELEASE}",
        "%{SUMMARY}",
        "%{DESCRIPTION}",
        "%{PACKAGER}",
        "%{URL}",
        "%{BUILDTIME}",
        "%{SIZE}",
        "%{ARCHIVESIZE}",
        "%{LICENSE}",
        "%{VENDOR}",
        "%{GROUP}",
        "%{BUILDHOST}",
        "%{SOURCERPM}",
    ])

    for rpm_path in rpms:
        fields = rpm_query(rpm_path, scalar_qf).split("\x1f")
        (
            name, arch, epoch, ver, rel, summary, desc, packager, url,
            buildtime, installed_size, archive_size, lic, vendor, group,
            buildhost, sourcerpm,
        ) = [f if f != "(none)" else "" for f in fields]
        if not epoch:
            epoch = "0"
        if not archive_size:
            archive_size = installed_size or "0"
        if not installed_size:
            installed_size = "0"
        if not buildtime:
            buildtime = str(int(time.time()))

        st = rpm_path.stat()
        pkg_size = st.st_size
        file_time = int(st.st_mtime)
        pkg_sha = hashlib.sha256(rpm_path.read_bytes()).hexdigest()
        hdr_start, hdr_end = compute_header_range(rpm_path)

        pkg_el = ET.SubElement(primary_root, f"{{{NS_COMMON}}}package", {"type": "rpm"})
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}name").text = name
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}arch").text = arch
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}version", {"epoch": epoch, "ver": ver, "rel": rel})
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}checksum", {"type": "sha256", "pkgid": "YES"}).text = pkg_sha
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}summary").text = summary
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}description").text = desc
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}packager").text = packager or "CucuDrive <packages@cucudrive.com>"
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}url").text = url or "https://cucudrive.com"
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}time", {"file": str(file_time), "build": buildtime})
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}size", {
            "package": str(pkg_size),
            "installed": installed_size,
            "archive": archive_size,
        })
        ET.SubElement(pkg_el, f"{{{NS_COMMON}}}location", {"href": rpm_path.name})

        fmt_el = ET.SubElement(pkg_el, f"{{{NS_COMMON}}}format")
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}license").text = lic or "GPL-3.0-only"
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}vendor").text = vendor or "CucuDrive"
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}group").text = group or "Applications/Internet"
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}buildhost").text = buildhost or "repo.cucudrive.com"
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}sourcerpm").text = sourcerpm
        ET.SubElement(fmt_el, f"{{{NS_RPM}}}header-range", {"start": str(hdr_start), "end": str(hdr_end)})

        append_dep_section(fmt_el, "provides", query_deps(rpm_path, "PROVIDENAME", "PROVIDEFLAGS", "PROVIDEVERSION"))
        append_dep_section(fmt_el, "requires", query_deps(rpm_path, "REQUIRENAME", "REQUIREFLAGS", "REQUIREVERSION"))
        append_dep_section(fmt_el, "recommends", query_deps(rpm_path, "RECOMMENDNAME", "RECOMMENDFLAGS", "RECOMMENDVERSION"))
        append_dep_section(fmt_el, "obsoletes", query_deps(rpm_path, "OBSOLETENAME", "OBSOLETEFLAGS", "OBSOLETEVERSION"))
        append_dep_section(fmt_el, "conflicts", query_deps(rpm_path, "CONFLICTNAME", "CONFLICTFLAGS", "CONFLICTVERSION"))

        files = query_files(rpm_path)
        for fname, is_dir in files:
            if fname.startswith(("/etc/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/")):
                attrs = {"type": "dir"} if is_dir else {}
                ET.SubElement(fmt_el, f"{{{NS_COMMON}}}file", attrs).text = fname

        fl_pkg = ET.SubElement(filelists_root, f"{{{NS_FILELISTS}}}package", {
            "pkgid": pkg_sha, "name": name, "arch": arch,
        })
        ET.SubElement(fl_pkg, f"{{{NS_FILELISTS}}}version", {"epoch": epoch, "ver": ver, "rel": rel})
        for fname, is_dir in files:
            attrs = {"type": "dir"} if is_dir else {}
            ET.SubElement(fl_pkg, f"{{{NS_FILELISTS}}}file", attrs).text = fname

        ot_pkg = ET.SubElement(other_root, f"{{{NS_OTHER}}}package", {
            "pkgid": pkg_sha, "name": name, "arch": arch,
        })
        ET.SubElement(ot_pkg, f"{{{NS_OTHER}}}version", {"epoch": epoch, "ver": ver, "rel": rel})

    entries = [
        write_xml_gz(repodata_dir, "primary", primary_root, NS_COMMON),
        write_xml_gz(repodata_dir, "filelists", filelists_root, NS_FILELISTS),
        write_xml_gz(repodata_dir, "other", other_root, NS_OTHER),
    ]

    ET.register_namespace("", NS_REPO)
    ET.register_namespace("rpm", NS_RPM)
    repomd = ET.Element(f"{{{NS_REPO}}}repomd")
    ET.SubElement(repomd, f"{{{NS_REPO}}}revision").text = str(int(time.time()))
    for e in entries:
        d_el = ET.SubElement(repomd, f"{{{NS_REPO}}}data", {"type": e["type"]})
        ET.SubElement(d_el, f"{{{NS_REPO}}}checksum", {"type": "sha256"}).text = e["checksum"]
        ET.SubElement(d_el, f"{{{NS_REPO}}}open-checksum", {"type": "sha256"}).text = e["open_checksum"]
        ET.SubElement(d_el, f"{{{NS_REPO}}}location", {"href": e["href"]})
        ET.SubElement(d_el, f"{{{NS_REPO}}}timestamp").text = str(e["timestamp"])
        ET.SubElement(d_el, f"{{{NS_REPO}}}size").text = str(e["size"])
        ET.SubElement(d_el, f"{{{NS_REPO}}}open-size").text = str(e["open_size"])

    repomd_bytes = b'<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(repomd, encoding="utf-8")
    (repodata_dir / "repomd.xml").write_bytes(repomd_bytes)
    print(f"-> Metadatos RPM-MD generados para {len(rpms)} paquete(s) en {repodata_dir}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"Uso: {sys.argv[0]} <directorio_rpm>", file=sys.stderr)
        sys.exit(1)
    build_repo(pathlib.Path(sys.argv[1]))
