"""Verify the NuGet packages against the original binary artifacts from a Satori build."""

import hashlib
import json
import re
import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile

SDK = "PublishWithSatoriGC"
NATIVE_SYMBOL = re.compile(r"\.(?:dbg|debug|dsym)(?:/|$)|(?:^|/)(?:ilc|crossgen2)\.pdb$", re.I)


def archive_files(archive):
    files = {}
    seen = set()
    for entry in archive.infolist():
        name = entry.filename
        if "\\" in name or name in seen or NATIVE_SYMBOL.search(name):
            raise ValueError(f"{archive.filename}: invalid or duplicate archive entry: {name}")
        seen.add(name)
        if not entry.is_dir():
            files[name] = entry
    return files


def fingerprint(archive, entry):
    with archive.open(entry) as stream:
        return entry.file_size, hashlib.file_digest(stream, "sha256").digest()


def same_names(actual, expected, label):
    if actual != expected:
        raise ValueError(f"{label}: missing {sorted(expected - actual)}, unexpected {sorted(actual - expected)}")


def binary_path(kind, name):
    if kind == "Runtime" and name.startswith("runtime/sharedFramework/"):
        return name.removeprefix("runtime/sharedFramework/")
    if kind == "AotSdk" and name.startswith("aotsdk/"):
        return name
    if kind == "AotTools" and name.startswith("tools/"):
        relative = name.removeprefix("tools/")
        return relative if relative.startswith("crossgen2-published/") else "ilc-published/" + relative
    return None


def check_pack(archive, files, kind, target):
    if kind in ("Runtime", "AotSdk"):
        prefix = "runtime/sharedFramework/" if kind == "Runtime" else "aotsdk/"
        if prefix + "System.Private.CoreLib.dll" not in files:
            raise ValueError(f"{archive.filename}: missing CoreLib in {prefix}")
    if kind == "Runtime":
        for name in files:
            if name.startswith("runtime/sharedFramework/") and (name.lower().endswith(".pdb") or "/pdb/" in name.lower()):
                raise ValueError(f"{archive.filename}: unexpected runtime symbols: {name}")
        if target["tools"]:
            host = "singlefilehost.exe" if target["os"] == "windows" else "singlefilehost"
            if "runtime/corehost/" + host not in files:
                raise ValueError(f"{archive.filename}: missing {host}")
        if target["os"] == "windows" and not any(re.fullmatch(r"runtime/sharedFramework/mscordaccore_[^/]+\.dll", n, re.I) for n in files):
            raise ValueError(f"{archive.filename}: missing versioned DAC")
    if kind == "AotTools" and not any(n.startswith("tools/") and n.lower().endswith(".pdb") for n in files):
        raise ValueError(f"{archive.filename}: missing managed compiler PDBs")


def verify(plan_path):
    plan = json.loads(plan_path.read_text(encoding="utf-8-sig"))
    version = plan["Version"]
    expected_readme = Path(plan["Readme"]).read_text(encoding="utf-8-sig").replace("__PACKAGE_VERSION__", version)
    expected = {SDK: (None, None)}
    payloads = {}
    for target in plan["Targets"]:
        rid = target["rid"]
        for kind in ("Runtime", "AotSdk", "AotTools") if target["tools"] else ("Runtime", "AotSdk"):
            expected[f"{SDK}.{kind}.{rid}"] = (kind, target)
        if "artifact" in target:
            payloads[target["artifact"]] = {}

    directory = plan_path.parent / "feed"
    directory.mkdir(exist_ok=True)
    packages = []
    with ZipFile(plan["Bundle"]["Path"]) as bundle:
        entries = archive_files(bundle)
        same_names(set(entries), {f"{name}.{version}.nupkg" for name in expected}, "NuGet artifact")
        for package_id, (kind, target) in expected.items():
            filename = f"{package_id}.{version}.nupkg"
            path = directory / filename
            with bundle.open(filename) as src, path.open("wb") as dest:
                shutil.copyfileobj(src, dest, 1024 * 1024)
            with ZipFile(path) as archive:
                files = archive_files(archive)
                specs = [name for name in files if name.endswith(".nuspec")]
                if len(specs) != 1:
                    raise ValueError(f"{filename}: expected one nuspec")
                meta = ET.fromstring(archive.read(specs[0])).find("{*}metadata")
                if meta.findtext("{*}id") != package_id or meta.findtext("{*}version") != version:
                    raise ValueError(f"{filename}: manifest ID or version differs")
                readme = archive.read("README.md").decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
                if readme != expected_readme:
                    raise ValueError(f"{filename}: embedded README differs")
                if kind is None:
                    props = ET.fromstring(archive.read("Sdk/Sdk.props"))
                    if props.findtext(".//SatoriPackageVersion") != version:
                        raise ValueError(f"{filename}: SDK references a different pack version")
                else:
                    check_pack(archive, files, kind, target)
                    if "artifact" in target:
                        payload = payloads[target["artifact"]]
                        for name, entry in files.items():
                            relative = binary_path(kind, name)
                            if relative is not None:
                                payload[relative] = fingerprint(archive, entry)
            with path.open("rb") as stream:
                digest = hashlib.file_digest(stream, "sha256").hexdigest()
            packages.append(dict(Id=package_id, Version=version, Path=str(path), Sha256=digest, IsSdk=kind is None))

    for item in plan["Binaries"]:
        expected_files = payloads[item["Name"]]
        with ZipFile(item["Path"]) as archive:
            files = archive_files(archive)
            same_names(set(files), set(expected_files), item["Name"])
            for name, entry in files.items():
                if fingerprint(archive, entry) != expected_files[name]:
                    raise ValueError(f"{item['Name']}: payload differs at {name}")

    (plan_path.parent / "packages.json").write_text(json.dumps(packages, indent=2), encoding="utf-8")
    print(f"Verified {len(packages)} packages and {len(payloads)} original binary archives for {version}.")


def compare_published(original, published):
    with ZipFile(original) as source, ZipFile(published) as remote:
        before, after = archive_files(source), archive_files(remote)
        after.pop(".signature.p7s", None)
        same_names(set(after), set(before), published)
        for name in before:
            if fingerprint(source, before[name]) != fingerprint(remote, after[name]):
                raise ValueError(f"{published}: existing NuGet payload differs at {name}")


if __name__ == "__main__":
    if sys.argv[1] == "--published":
        compare_published(sys.argv[2], sys.argv[3])
    else:
        verify(Path(sys.argv[1]))
