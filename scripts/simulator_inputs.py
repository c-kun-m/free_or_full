"""Compare the staged iPhone app and XcodeGen inputs with the packaged source.

The ZIP comment catches stale builds of the same marketing version. It is
not a signature and does not establish the provenance of a third-party ZIP.
"""

import hashlib
import shutil
from pathlib import Path, PurePosixPath


APP = "PhoneAssistant/"
CATALOG = APP + "Assets.xcassets/"
PRIVACY = "PrivacyInfo.xcprivacy"


def is_app_input(name):
    path = PurePosixPath(name)
    return (name in ("project.yml", APP + PRIVACY) or (name.startswith(APP) and path.suffix == ".swift")
            or name.startswith(CATALOG))


def stage_swift(source: Path, destination: Path):
    """Preserve Swift modules and the app privacy manifest in isolated builds."""
    for file in sorted(source.rglob("*")):
        if file.is_symlink():
            raise ValueError("Unexpected link in Swift sources")
        if not file.is_file() or not (file.suffix == ".swift" or file == source / PRIVACY):
            continue
        target = destination / file.relative_to(source)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(file, target)


def app_stamp(files):
    selected = sorted(name for name in files if is_app_input(name))
    if not {"project.yml", "PhoneAssistant/PhoneAssistantApp.swift", CATALOG + "Contents.json"} <= set(selected):
        raise ValueError("Incomplete simulator source")
    digest = hashlib.sha256()
    for name in selected:
        data = files[name]
        if PurePosixPath(name).suffix in {".swift", ".json", ".yml", ".xcprivacy"}:
            data = data.replace(b"\r\n", b"\n")
        digest.update(name.encode("utf-8") + b"\0" + hashlib.sha256(data).digest())
    return b"phone-assistant-ios-inputs-v1:" + digest.hexdigest().encode("ascii")


def staged_stamp(stage: Path):
    files = {}
    for path in stage.rglob("*"):
        if path.is_symlink():
            raise ValueError("Unexpected link in simulator build inputs")
        name = path.relative_to(stage).as_posix()
        if path.is_file() and is_app_input(name):
            files[name] = path.read_bytes()
    return app_stamp(files)


def archive_stamp(files):
    prefix = "apps/ios/"
    return app_stamp({name[len(prefix):]: data for name, data in files.items() if name.startswith(prefix)})
