"""Compare the staged iPhone app and XcodeGen inputs with the packaged source.

The ZIP comment catches stale builds of the same marketing version. It is
not a signature and does not establish the provenance of a third-party ZIP.
"""

import hashlib
from pathlib import Path, PurePosixPath


APP = "PhoneAssistant/"
CATALOG = APP + "Assets.xcassets/"


def is_app_input(name):
    path = PurePosixPath(name)
    return (name == "project.yml" or (str(path.parent) == "PhoneAssistant" and path.suffix == ".swift")
            or name.startswith(CATALOG))


def app_stamp(files):
    selected = sorted(name for name in files if is_app_input(name))
    if not {"project.yml", "PhoneAssistant/PhoneAssistantApp.swift", CATALOG + "Contents.json"} <= set(selected):
        raise ValueError("Incomplete simulator source")
    digest = hashlib.sha256()
    for name in selected:
        data = files[name]
        if PurePosixPath(name).suffix in {".swift", ".json", ".yml"}:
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
