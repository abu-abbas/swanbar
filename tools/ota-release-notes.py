"""Write the plain-text change list that is signed into the OTA manifest.

Usage: python3 -I tools/ota-release-notes.py VERSION HEAD_COMMIT OUTPUT_FILE

The list comes from the pull requests merged into main since the previous
release tag, read from git history only (no network, no extra token scope):
GitHub merge commits ("Merge pull request #N from ...", title in the body) and
squash merges ("Title (#N)"). Commits pushed straight to main are listed only
when no pull request was merged. The output is plain text, never Markdown or
HTML, and is kept within OTA_NOTES_MAX_BYTES so the signer accepts it.
"""
import re
import subprocess
import sys
import unicodedata

# Keep in step with OTARelease.maximumReleaseNotesBytes.
OTA_NOTES_MAX_BYTES = 4000
MAX_ENTRIES = 25
MAX_TITLE = 120
MERGE = re.compile(r"\AMerge pull request #([0-9]+) from \S+\Z")
SQUASH = re.compile(r"\A(.+?) \(#([0-9]+)\)\Z")


def clean(text):
    # Drop control and invisible format characters (bidi overrides included),
    # collapse whitespace and cap the length of a single line.
    kept = "".join(" " if c.isspace() else c for c in text
                   if unicodedata.category(c) not in {"Cc", "Cf", "Co", "Cs"} or c.isspace())
    line = " ".join(kept.split())
    return line if len(line) <= MAX_TITLE else line[:MAX_TITLE - 1].rstrip() + "…"


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def previous_tag(version, head):
    try:
        return git("describe", "--tags", "--abbrev=0", "--match", "v[0-9]*.[0-9]*.[0-9]*",
                   "--exclude", f"v{version}", head).strip()
    except subprocess.CalledProcessError:
        return ""


def entries(version, head):
    base = previous_tag(version, head)
    revision = f"{base}..{head}" if base else head
    log = git("log", "--first-parent", "--reverse", "--format=%s%x00%b%x1e", revision)
    pulls, direct = [], []
    for record in log.split("\x1e"):
        record = record.strip("\n")
        if not record:
            continue
        subject, _, body = record.partition("\x00")
        subject = subject.strip()
        merge, squash = MERGE.match(subject), SQUASH.match(subject)
        if merge:
            title = next((clean(line) for line in body.splitlines() if clean(line)), "")
            pulls.append(f"{title} (#{merge.group(1)})" if title else f"Pull request #{merge.group(1)}")
        elif squash:
            pulls.append(f"{clean(squash.group(1))} (#{squash.group(2)})")
        elif clean(subject):
            direct.append(clean(subject))
    return pulls or direct


def render(items):
    for count in range(min(len(items), MAX_ENTRIES), -1, -1):
        lines = [f"- {item}" for item in items[:count]]
        if count < len(items):
            rest = len(items) - count
            lines.append(f"- and {rest} more change{'s' if rest != 1 else ''} (see the GitHub release)")
        text = "\n".join(lines or ["- Maintenance release"]) + "\n"
        if len(text.encode()) <= OTA_NOTES_MAX_BYTES:
            return text
    raise SystemExit("release notes do not fit")


def main():
    if len(sys.argv) != 4 or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", sys.argv[1]):
        raise SystemExit("usage: ota-release-notes.py VERSION HEAD_COMMIT OUTPUT_FILE")
    version, head, output = sys.argv[1:]
    with open(output, "x", encoding="utf-8") as handle:
        handle.write(render(entries(version, head)))


if __name__ == "__main__":
    main()
