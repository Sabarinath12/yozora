"""run the rootful maintainer scripts against a disposable applications directory"""

from pathlib import Path
import subprocess
import tempfile

scripts = Path("packaging/DEBIAN")


def configure(root, success=True, version="2.8.0-stable"):
    script = (scripts / "postinst").read_text()
    script = script.replace("@VERSION@", version)
    script = script.replace("/var/jb", str(root / "var/jb")).replace("APP=/Applications/", f"APP={root}/Applications/")
    script = script.split("chown -R mobile:wheel", 1)[0]
    script = script.replace('"$KILLALL" -9 Yozora', 'true')
    assert 'APP=/Applications/' not in script and '"$KILLALL" -9' not in script
    result = subprocess.run(["/bin/sh", "-s", "configure"], text=True, input=script, capture_output=True)
    assert (result.returncode == 0) == success, result.stderr


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    app = root / "Applications/Yozora.app"
    payload = root / "var/jb/Applications/Yozora.app"
    app.parent.mkdir()
    configure(root, False)
    for version in ("first", "upgrade"):
        payload.mkdir(parents=True)
        (payload / "Yozora").write_text(version)
        (payload / "Yozora").chmod(0o755)
        (payload / "Info.plist").write_text(version)
        configure(root)
        assert (app / "Yozora").read_text() == version
        assert (app / ".yozora-rootful-move").is_file()
        assert not payload.exists()
        configure(root)
        assert (app / "Yozora").read_text() == version
    staged = app.with_name("Yozora.app.dpkg-new")
    previous = app.with_name("Yozora.app.dpkg-old")
    app.rename(staged)
    previous.mkdir()
    (previous / "Yozora").write_text("old")
    configure(root)
    assert (app / "Yozora").read_text() == "upgrade"
    assert not staged.exists() and not previous.exists()
    configure(root, False, "2.9.0-stable")
    payload.mkdir()
    (payload / "Info.plist").write_text("incomplete")
    configure(root, False)
    assert (app / "Yozora").read_text() == "upgrade"
    assert (payload / "Info.plist").exists()
    (payload / "Yozora").symlink_to(app / "Yozora")
    configure(root, False)
    assert (app / "Yozora").read_text() == "upgrade"
print("deb: fresh install, upgrade, repeated configure and incomplete payload passed")
