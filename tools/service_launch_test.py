"""Run after swift test and packaging in a logged-in macOS desktop.

If the shell cannot access LaunchServices, run --prepare, open each printed
debug bundle once in the desktop session, then run --verify.
"""
from pathlib import Path
import argparse
import json
import plistlib
import shutil
import subprocess

repo = Path(__file__).resolve().parent.parent
work = repo / "build/service-launch-test"
scenarios = ["ui", "service", "warm", "here"]
source = work / "内容.txt"
archive = work / "收球照片.zip"


def prepare(scenario):
    app = work / f"ZunoProbe-{scenario}.app"
    shutil.copytree(repo / "build/Zuno.app", app, symlinks=True)
    shutil.copy2(repo / ".build/debug/PeaZip27", app / "Contents/MacOS/Zuno")
    desktop = work / f"{scenario}-Desktop"
    desktop.mkdir()
    config = dict(PEAZIP_TEST_LAUNCH_KIND="service" if scenario in ("service", "here") else "ui",
                  PEAZIP_TEST_REPORT=str(work / f"{scenario}.json"),
                  PEAZIP_TEST_DESKTOP=str(desktop))
    if scenario != "ui":
        config["PEAZIP_TEST_ARCHIVE"] = str(archive)
    if scenario == "here":
        config["PEAZIP_TEST_EXTRACT_HERE"] = "1"
    path = app / "Contents/Info.plist"
    info = plistlib.loads(path.read_bytes())
    if scenario == "here":
        assert any(item["NSMessage"] == "peaExtractHere" and
                   item["NSMenuItem"]["default"] == "用 Zuno 解压到当前文件夹"
                   for item in info["NSServices"])
    for key in ("NSServices", "CFBundleDocumentTypes", "UTImportedTypeDeclarations", "UTExportedTypeDeclarations"):
        info.pop(key, None)
    info.update(CFBundleName=app.stem, CFBundleIdentifier=f"com.yww.pea27.launch-probe.{scenario}",
                SUEnableAutomaticChecks=False, ZunoLaunchProbe=config)
    path.write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(app)], check=True)
    return app


def verify(scenario):
    report = work / f"{scenario}.json"
    if not report.exists():
        raise RuntimeError(f"No completion report for {scenario}. Launch the isolated bundle in a GUI session.")
    data = json.loads(report.read_text())
    expected = 0 if scenario in ("service", "here") else 1
    assert data["pendingExtractions"] == 0, f"Extraction timed out: {data}"
    assert data["maxVisibleWindows"] == expected, data
    assert data["backgroundOnly"] == (scenario in ("service", "here")), data
    assert (data["firstWindowMS"] >= 0) == bool(expected), data
    if scenario == "here":
        assert (work / "内容 (2).txt").read_bytes() == source.read_bytes()
        assert not (work / archive.stem).exists()
    elif scenario != "ui":
        output = work / f"{scenario}-Desktop/收球照片/内容.txt"
        assert output.read_bytes() == source.read_bytes()
    print(f"PASS {scenario}: {data}", flush=True)


parser = argparse.ArgumentParser(description=__doc__)
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--prepare", action="store_true")
mode.add_argument("--verify", action="store_true")
args = parser.parse_args()
if not args.verify:
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    source.write_text("后台解压的内容校验", encoding="utf-8")
    subprocess.run([str(repo / "assets/engine/7z/7z"), "a", str(archive), str(source)],
                   check=True, stdout=subprocess.DEVNULL)
    for scenario in scenarios:
        app = prepare(scenario)
        print(app, flush=True)
        if not args.prepare:
            subprocess.run(["/usr/bin/open", "-n", "-W", "-g", str(app)], check=True, timeout=30)
            verify(scenario)
else:
    for scenario in scenarios:
        verify(scenario)
