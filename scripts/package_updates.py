#!/usr/bin/env python3
"""Compare installed APK identities with APK's repository-resolved world."""
import io
import json
import sys
import tarfile


def records(stream):
    """Read only package identity fields, not installed file metadata."""
    fields = {}
    for line in io.TextIOWrapper(stream, encoding="utf-8"):
        line = line.rstrip("\n")
        if not line:
            if fields:
                yield identity(fields)
                fields = {}
        elif line[:2] in ("P:", "V:", "C:"):
            key, value = line.split(":", 1)
            if key in fields:
                raise ValueError("duplicate APK identity field")
            fields[key] = value
    if fields:
        yield identity(fields)


def identity(fields):
    if set(fields) != {"P", "V", "C"} or not all(fields.values()):
        raise ValueError("incomplete APK package identity")
    return fields["P"], fields["V"], fields["C"]


def member_stream(archive, name):
    matches = [member for member in archive.getmembers() if member.name == name]
    if len(matches) != 1 or not matches[0].isfile():
        raise ValueError(f"missing or duplicate archive member: {name}")
    return archive.extractfile(matches[0])


def changed(path):
    with tarfile.open(path, "r:*") as archive:
        selected = json.load(member_stream(archive, "selected.json"))
        if not isinstance(selected, list) or not selected:
            raise ValueError("APK query must return a nonempty package array")
        wanted = {}
        for package in selected:
            if not isinstance(package, dict) or any(
                not isinstance(package.get(key), str) or not package[key]
                for key in ("name", "version")
            ):
                raise ValueError("invalid APK query package")
            name, version = package["name"], package["version"]
            if name in wanted:
                raise ValueError(f"duplicate APK query package: {name}")
            wanted[name] = version
        installed = {}
        for name, version, checksum in records(member_stream(archive, "lib/apk/db/installed")):
            if name in installed:
                raise ValueError(f"duplicate installed package: {name}")
            installed[name] = (version, checksum)
        if not installed:
            raise ValueError("installed APK database contains no packages")
        resolved = {}
        indexes = [member for member in archive.getmembers()
                   if member.name.startswith("var/cache/apk/APKINDEX.")
                   and member.name.endswith(".tar.gz")]
        if not indexes:
            raise ValueError("archive contains no APK repository indexes")
        for member in indexes:
            if not member.isfile():
                raise ValueError("APK repository index must be a regular file")
            # Signed APK indexes concatenate signature and data tar streams.
            with tarfile.open(fileobj=archive.extractfile(member), mode="r:gz",
                              ignore_zeros=True) as index:
                for name, version, checksum in records(member_stream(index, "APKINDEX")):
                    if wanted.get(name) != version:
                        continue
                    if name in resolved and resolved[name] != (version, checksum):
                        raise ValueError(f"ambiguous repository checksum: {name}-{version}")
                    resolved[name] = (version, checksum)
        missing = wanted.keys() - resolved.keys()
        if missing:
            raise ValueError("missing selected repository checksum: " + ", ".join(sorted(missing)))
        return installed != resolved


def main():
    try:
        if len(sys.argv) != 2:
            raise ValueError("usage: package_updates.py ARCHIVE")
        print("true" if changed(sys.argv[1]) else "false")
    except (OSError, ValueError, tarfile.TarError, EOFError, UnicodeError) as error:
        print(f"Package comparison failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
