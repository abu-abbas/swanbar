#!/usr/bin/env python3
"""Checks the components of a CycloneDX SBOM against the NVD for known CVEs.

    python3 -I tools/cve_scan.py sbom.cdx.json [--allowlist engine/cve-allowlist] [--json report.json]

For each component with a CPE, it downloads every CVE NVD lists for that product and keeps
those whose vulnerable configurations cover the component's exact version (version ranges
are evaluated here, so a CVE fixed in an earlier release doesn't count). CVEs listed in the
allowlist (one "CVE-ID reason" per line, after triage) are reported but not counted.

Prints a Markdown summary and exits 0 when nothing new is found, 1 when something is, and
2 when NVD couldn't be checked. Set NVD_API_KEY for a higher rate limit.
"""
import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NVD = "https://services.nvd.nist.gov/rest/json/cves/2.0"


def version_key(version):
    """Comparable key: 3.5.10 > 3.5.9, 1.1.1w > 1.1.1v."""
    key = []
    for part in re.split(r"[.\-_]", version):
        match = re.match(r"^(\d*)(.*)$", part)
        number, rest = match.group(1), match.group(2)
        key.append((int(number) if number else -1, rest))
    return key


def covers(match, version):
    """Whether one NVD cpeMatch entry marks `version` vulnerable."""
    if not match.get("vulnerable"):
        return False
    fields = match.get("criteria", "").split(":")
    if len(fields) < 6:
        return False
    exact = fields[5]
    if exact not in ("*", "-"):
        return version_key(exact) == version_key(version)
    v = version_key(version)
    if "versionStartIncluding" in match and v < version_key(match["versionStartIncluding"]):
        return False
    if "versionStartExcluding" in match and v <= version_key(match["versionStartExcluding"]):
        return False
    if "versionEndIncluding" in match and v > version_key(match["versionEndIncluding"]):
        return False
    if "versionEndExcluding" in match and v >= version_key(match["versionEndExcluding"]):
        return False
    return exact == "*"


def product_prefix(cpe):
    fields = cpe.split(":")
    return ":".join(fields[:5]) + ":"


def fetch_all(product_cpe):
    """Every CVE NVD has for a vendor:product, paged."""
    headers = {"User-Agent": "swanbar-cve-scan"}
    if os.environ.get("NVD_API_KEY"):
        headers["apiKey"] = os.environ["NVD_API_KEY"]
    delay = 1 if "apiKey" in headers else 6.5
    results, start = [], 0
    while True:
        query = urllib.parse.urlencode({
            "virtualMatchString": product_cpe + "*",
            "resultsPerPage": 2000,
            "startIndex": start,
        })
        for attempt in range(5):
            try:
                with urllib.request.urlopen(urllib.request.Request(f"{NVD}?{query}", headers=headers), timeout=60) as response:
                    page = json.load(response)
                break
            except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as error:
                if attempt == 4:
                    raise RuntimeError(f"NVD query for {product_cpe} failed: {error}")
                time.sleep(delay * (attempt + 2))
        results.extend(page.get("vulnerabilities", []))
        start += page.get("resultsPerPage", 0)
        time.sleep(delay)
        if start >= page.get("totalResults", 0) or page.get("resultsPerPage", 0) == 0:
            return results


def nodes(configurations):
    for configuration in configurations:
        for node in configuration.get("nodes", []):
            yield node


def severity(cve):
    metrics = cve.get("metrics", {})
    for key in ("cvssMetricV40", "cvssMetricV31", "cvssMetricV30", "cvssMetricV2"):
        for metric in metrics.get(key, []):
            data = metric.get("cvssData", {})
            return data.get("baseSeverity") or metric.get("baseSeverity") or "UNKNOWN", data.get("baseScore")
    return "UNSCORED", None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("sbom")
    parser.add_argument("--allowlist")
    parser.add_argument("--json")
    args = parser.parse_args()

    with open(args.sbom) as file:
        sbom = json.load(file)
    allowed = {}
    if args.allowlist and os.path.exists(args.allowlist):
        with open(args.allowlist) as file:
            for line in file:
                line = line.strip()
                if line and not line.startswith("#"):
                    cve_id, _, reason = line.partition(" ")
                    allowed[cve_id] = reason.strip()

    findings, checked = [], []
    try:
        for component in sbom.get("components", []):
            cpe = component.get("cpe")
            if not cpe:
                continue
            version = component["version"]
            prefix = product_prefix(cpe)
            checked.append(f"{component['name']} {version}")
            for item in fetch_all(prefix):
                cve = item["cve"]
                hit = any(
                    match.get("criteria", "").startswith(prefix) and covers(match, version)
                    for node in nodes(cve.get("configurations", []))
                    for match in node.get("cpeMatch", [])
                )
                if not hit:
                    continue
                level, score = severity(cve)
                description = next((d["value"] for d in cve.get("descriptions", []) if d.get("lang") == "en"), "")
                findings.append({
                    "id": cve["id"],
                    "component": component["name"],
                    "version": version,
                    "severity": level,
                    "score": score,
                    "published": cve.get("published", ""),
                    "summary": description[:300],
                    "url": f"https://nvd.nist.gov/vuln/detail/{cve['id']}",
                    "allowlisted": allowed.get(cve["id"]),
                })
    except RuntimeError as error:
        print(f"Couldn't check NVD: {error}")
        return 2

    new = [f for f in findings if f["allowlisted"] is None]
    print(f"Checked {', '.join(checked)} against NVD.")
    if not findings:
        print("No known CVEs affect these versions.")
    for finding in sorted(findings, key=lambda f: (f["allowlisted"] is not None, f["id"])):
        note = f" (allowlisted: {finding['allowlisted']})" if finding["allowlisted"] is not None else ""
        print(f"- {finding['id']} {finding['severity']} {finding['score'] or ''} in {finding['component']} {finding['version']}{note}: {finding['url']}")
    if args.json:
        with open(args.json, "w") as file:
            json.dump({"checked": checked, "findings": findings, "new": [f["id"] for f in new]}, file, indent=2)
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
