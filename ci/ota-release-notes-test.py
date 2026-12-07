"""Check tools/ota-release-notes.py against real git histories."""
import os
from pathlib import Path
import subprocess
import tempfile

SCRIPT = Path(__file__).resolve().parent.parent / "tools" / "ota-release-notes.py"
LIMIT = 4000  # OTAReleaseNotes.maximumBytes


def git(repo, *args):
    env = dict(os.environ, GIT_AUTHOR_NAME="CI", GIT_AUTHOR_EMAIL="ci@example.invalid",
               GIT_COMMITTER_NAME="CI", GIT_COMMITTER_EMAIL="ci@example.invalid",
               GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True,
                          text=True, env=env).stdout.strip()


def commit(repo, message, body=None):
    extra = ["-m", body] if body else []
    git(repo, "commit", "--allow-empty", "-q", "-m", message, *extra)


def merge(repo, number, title, branch="topic"):
    git(repo, "checkout", "-q", "-b", branch)
    commit(repo, "Work on " + branch)
    git(repo, "checkout", "-q", "main")
    git(repo, "merge", "--no-ff", "-q", branch, "-m", f"Merge pull request #{number} from owner/{branch}",
        "-m", title)
    git(repo, "branch", "-q", "-D", branch)


def notes(repo, version):
    output = Path(repo) / "notes.txt"
    if output.exists():
        output.unlink()
    subprocess.run(["python3", "-I", str(SCRIPT), version, git(repo, "rev-parse", "HEAD"), str(output)],
                   check=True, cwd=repo)
    text = output.read_text(encoding="utf-8")
    assert len(text.encode()) <= LIMIT and text.endswith("\n"), text
    assert all(c == "\n" or (c.isprintable() and c not in "‮​") for c in text), repr(text)
    return text


def new_repo(base):
    repo = Path(base) / "repo"
    repo.mkdir()
    git(repo, "init", "-q", "-b", "main")
    return repo


def test_pull_requests_since_previous_release():
    with tempfile.TemporaryDirectory() as base:
        repo = new_repo(base)
        commit(repo, "Initial")
        merge(repo, 3, "Old change")
        git(repo, "tag", "v1.2.3")
        merge(repo, 14, "Show OTA change list in Settings")
        commit(repo, "Fix rollback reconnect (#15)")
        commit(repo, "Direct maintenance commit")
        merge(repo, 16, "Spoof‮gpj.exe \x1b[31m  title\twith   gaps")
        expected = ("- Show OTA change list in Settings (#14)\n"
                    "- Fix rollback reconnect (#15)\n"
                    "- Spoofgpj.exe [31m title with gaps (#16)\n")
        assert notes(repo, "1.2.4") == expected, notes(repo, "1.2.4")
        # Resuming an orphaned tag on this commit still compares with the previous release.
        git(repo, "tag", "v1.2.4")
        assert notes(repo, "1.2.4") == expected
        # Refuses to overwrite an existing file.
        output = Path(repo) / "notes.txt"
        assert subprocess.run(["python3", "-I", str(SCRIPT), "1.2.4", "HEAD", str(output)],
                              cwd=repo, capture_output=True).returncode != 0


def test_direct_commits_and_first_release():
    with tempfile.TemporaryDirectory() as base:
        repo = new_repo(base)
        commit(repo, "Initial import")
        commit(repo, "Add menu bar client")
        assert notes(repo, "1.0.0") == "- Initial import\n- Add menu bar client\n"
        git(repo, "tag", "v1.0.0")
        commit(repo, "x" * 300)
        text = notes(repo, "1.0.1")
        assert text == "- " + "x" * 119 + "…\n", text


def test_limits():
    with tempfile.TemporaryDirectory() as base:
        repo = new_repo(base)
        commit(repo, "Initial")
        git(repo, "tag", "v2.0.0")
        for number in range(100, 140):
            commit(repo, f"Change {number} (#{number})")
        lines = notes(repo, "2.0.1").splitlines()
        assert len(lines) == 26 and lines[0] == "- Change 100 (#100)", lines
        assert lines[-1] == "- and 15 more changes (see the GitHub release)", lines[-1]
        git(repo, "tag", "v2.0.1")
        for number in range(200, 230):
            commit(repo, "é" * 150 + f" (#{number})")
        lines = notes(repo, "2.0.2").splitlines()
        assert lines[-1].startswith("- and ") and len(lines) < 26, lines


def test_empty_range():
    with tempfile.TemporaryDirectory() as base:
        repo = new_repo(base)
        commit(repo, "Initial")
        git(repo, "tag", "v3.0.0")
        merge(repo, 9, "   ")
        assert notes(repo, "3.0.1") == "- Pull request #9\n"


if __name__ == "__main__":
    for test in (test_pull_requests_since_previous_release, test_direct_commits_and_first_release,
                 test_limits, test_empty_range):
        test()
        print(f"{test.__name__}: passed")
