"""Run the actual draft job shell with a stateful mock GitHub API."""
from hashlib import sha256
import json
import os
from pathlib import Path
import subprocess
import tempfile
from textwrap import dedent


def test(scenario):
    source = Path(".github/workflows/release.yml").read_text()
    script = dedent(source.split("- name: Validate assets and create draft", 1)[1].split("run: |\n", 1)[1])
    with tempfile.TemporaryDirectory() as temporary:
        base = Path(temporary)
        assets = base / "assets"
        assets.mkdir()
        bin_path = base / "bin"
        bin_path.mkdir()
        status = base / "state"
        version = "1.2.1"
        commit = "a" * 40
        package = f"SwanBar-{version}-ota.zip"
        for name in [package, f"SwanBar-{version}.dmg", "manifest.sig", "openssl.tar.gz",
                     "strongswan.tar.bz2", "engine.tar.gz.sha256", "sbom.cdx.json"]:
            (assets / name).write_text(name)

        def checksum(path):
            return sha256(path.read_bytes()).hexdigest()

        def line(path):
            return f"{checksum(path)}  {path.name}\n"

        (assets / "manifest.json").write_text(json.dumps({
            "version": version,
            "artifactFilename": package,
            "artifactURL": f"https://github.com/example/test/releases/download/v{version}/{package}"
            if scenario != "manifest" else "https://github.com/example/test/releases/download/v0.0.1/bad.zip",
            "artifactSize": (assets / package).stat().st_size,
            "sha256": checksum(assets / package),
        }))
        for file in [package, f"SwanBar-{version}.dmg"]:
            (assets / (file + ".sha256")).write_text(line(assets / file))
        inventory = assets / "release-inventory.sha256"
        inventory.write_text("".join(line(p) for p in sorted(assets.iterdir())))
        tag = f"v{version}"
        resume = scenario in {"orphan-resume", "conflicting-resume"}
        initial_tag = "b" * 40 if scenario == "conflicting-resume" else commit if resume else ""
        status.write_text(json.dumps({"ref": initial_tag, "draft": None, "assets": []}))
        gh = bin_path / "gh"
        gh.write_text(dedent("""\
            #!/usr/bin/env python3
            import hashlib, json, os, sys
            from pathlib import Path

            args = sys.argv[1:]
            state_file = Path(os.environ["STATE"])
            state = json.loads(state_file.read_text())
            scenario, tag, sha = [os.environ[key] for key in ["SCENARIO", "TAG", "COMMIT"]]
            if "--paginate" in args:
                if "/matching-refs/" in args[2] and state["ref"]:
                    print("refs/tags/" + tag)
                elif args[2].endswith("/releases") and scenario == "duplicate":
                    print(tag)
            elif args[1] == "--method":
                method, endpoint = args[2:4]
                fields = dict(field.split("=", 1) for field in args[5::2])
                if endpoint.endswith("/git/refs") and method == "POST":
                    assert not state["ref"] and fields == {"ref": "refs/tags/" + tag, "sha": sha}
                    state["ref"] = sha
                    print("{}")
                elif endpoint.endswith("/releases") and method == "POST":
                    assert state["ref"] == sha and not state["draft"]
                    if scenario == "interrupted":
                        sys.exit(1)
                    assert fields["tag_name"] == tag and fields["target_commitish"] == sha and fields["draft"] == "true"
                    state["draft"] = dict(id=17, draft=True, tag_name="untagged-fixture" if scenario == "untagged" else tag,
                                         target_commitish=sha, name=fields["name"], html_url="https://example.test/draft/17",
                                         upload_url="https://uploads.github.com/repos/example/test/releases/17/assets{?name}")
                    print(json.dumps(state["draft"]))
                elif endpoint.endswith("/releases/17") and method == "PATCH":
                    assert set(fields) <= {"name", "tag_name", "target_commitish"}
                    assert state["draft"]["draft"], "Never edit a published release"
                    state["draft"]["name"] = fields["name"]
                    # Model Release #5: a title-only edit can drop the draft's tag.
                    state["draft"]["tag_name"] = fields.get("tag_name", "untagged-fixture")
                    state["draft"]["target_commitish"] = fields.get("target_commitish", sha)
                    response = dict(state["draft"])
                    if fields["name"] == "SwanBar " + tag:
                        if scenario in {"bad-response", "bad-persisted", "lost-response", "published"}:
                            state["draft"]["tag_name"] = "untagged-fixture"
                        if scenario == "bad-response":
                            response = dict(state["draft"])
                        if scenario == "lost-response":
                            state_file.write_text(json.dumps(state))
                            sys.exit(1)
                        if scenario == "published":
                            state["draft"]["draft"] = False
                    print(json.dumps(response))
                else:
                    sys.exit(2)
            elif "/git/ref/tags/" in args[1]:
                print(json.dumps(dict(ref="refs/tags/" + tag, object=dict(type="commit", sha=state["ref"]))))
            elif args[1].endswith("/releases/17"):
                print(json.dumps(dict(state["draft"], assets=state["assets"])))
            else:
                sys.exit(2)
            state_file.write_text(json.dumps(state))
            """))
        curl = bin_path / "curl"
        curl.write_text(dedent("""\
            #!/usr/bin/env python3
            import hashlib, json, os, sys
            from pathlib import Path

            sys.stdin.read()
            state_file = Path(os.environ["STATE"])
            state = json.loads(state_file.read_text())
            name = sys.argv[-1].split("?name=", 1)[1]
            scenario = os.environ["SCENARIO"]
            assert not any(item["name"] == name for item in state["assets"])
            if scenario == "partial" and len(state["assets"]) == 2:
                sys.exit(1)
            digest = hashlib.sha256(Path(name).read_bytes()).hexdigest()
            if scenario == "digest" and len(state["assets"]) == 2:
                digest = "invalid"
            state["assets"].append(dict(name=name, digest="sha256:" + digest, state="uploaded"))
            state_file.write_text(json.dumps(state))
            """))
        for executable in (gh, curl):
            executable.chmod(0o755)
        env = dict(os.environ, PATH=f"{bin_path}:{os.environ['PATH']}", VERSION=version, COMMIT=commit,
                   EXPECTED_COMMIT=commit, GH_REPO="example/test", GH_TOKEN="mock-token", GITHUB_RUN_ID="9",
                   INVENTORY=checksum(inventory), SCENARIO=scenario, STATE=str(status), TAG=tag,
                   RESUME=str(resume).lower())
        result = subprocess.run(["bash", "-c", script], cwd=assets, env=env, capture_output=True, text=True)
        state = json.loads(status.read_text())
        ready = scenario in {"success", "orphan-resume"}
        assert (result.returncode == 0) == ready, result.stdout + result.stderr
        draft = state["draft"]
        if ready:
            assert state["ref"] == commit and draft["draft"] and draft["tag_name"] == tag
            assert draft["name"] == f"SwanBar {tag}" and len(state["assets"]) == 10
        elif scenario in {"untagged", "partial", "digest", "bad-response", "bad-persisted", "lost-response"}:
            assert draft["draft"] and draft["name"].startswith("[UNVERIFIED - DO NOT PUBLISH]")
            if scenario in {"bad-response", "bad-persisted", "lost-response"}:
                assert "warning is present" in result.stdout
                assert draft["tag_name"] == tag
        elif scenario == "published":
            assert not draft["draft"]
            assert "warning could not be confirmed" in result.stdout
        else:
            assert draft is None
        if scenario == "conflicting-resume":
            assert state["ref"] == initial_tag
        if scenario == "interrupted":
            assert state["ref"] == commit
        print(f"{scenario}: passed")


if __name__ == "__main__":
    for case in ("success", "manifest", "untagged", "conflicting-resume", "duplicate",
                 "partial", "digest", "interrupted", "orphan-resume", "bad-response", "bad-persisted",
                 "lost-response", "published"):
        test(case)
