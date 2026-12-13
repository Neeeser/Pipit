#!/usr/bin/env python3
"""Report upstream changes to the models and Swift packages Pipit pins.

Pipit downloads its speech models from its own copies on the Hugging Face Hub
(scripts/model-mirrors.json) and pins its speech packages to exact versions in
Package.swift. A new upstream revision changes transcription or speaker
results, so it is adopted only after a benchmark run. This script finds what
is waiting to be evaluated:

- an upstream model repository whose `main` moved past the recorded commit,
  with the files that changed;
- a copy whose `main` is no longer the recorded commit, which means the files
  people download changed without a pin change;
- a Swift package with a GitHub release newer than its exact pin;
- a repository or recorded commit that no longer exists upstream or in a copy.

It prints one line per item and writes a Markdown report. With --verify it
instead checks that each copy holds its upstream commit's files byte for byte,
model cards and Git settings aside.

    python3 scripts/check-upstream-models.py --report upstream-report.md
    python3 scripts/check-upstream-models.py --verify

The report run exits 0 whether or not anything changed. --verify exits 1 when
a copy differs from its upstream commit. A network or API failure exits 1.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
RECORD = REPO_ROOT / "scripts" / "model-mirrors.json"
PACKAGE_MANIFEST = REPO_ROOT / "Package.swift"
HUB = "https://huggingface.co"
# Files a copy may change without changing a model file. A copy with its own
# model card lists that card's digest in its own SHA256SUMS; every file the
# list names is still compared directly.
NOT_LOADED = {"README.md", ".gitattributes", "SHA256SUMS"}


@dataclass
class Finding:
    title: str
    detail: list[str]


def fetch(url: str, headers: dict[str, str] | None = None) -> tuple[bytes, dict[str, str]]:
    request = urllib.request.Request(url, headers={"User-Agent": "pipit-upstream-check", **(headers or {})})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read(), dict(response.headers)


def hub_json(path: str) -> object:
    body, _ = fetch(f"{HUB}/api/models/{path}")
    return json.loads(body)


def hub_head(repo: str) -> str:
    info = hub_json(f"{repo}/revision/main")
    assert isinstance(info, dict)
    return str(info["sha"])


def hub_files(repo: str, revision: str) -> dict[str, str]:
    """Every file at a revision, mapped to its content hash."""
    files: dict[str, str] = {}
    url: str | None = f"{HUB}/api/models/{repo}/tree/{revision}?recursive=true&expand=false"
    while url:
        body, headers = fetch(url)
        for entry in json.loads(body):
            if entry.get("type") != "file":
                continue
            lfs = entry.get("lfs") or {}
            files[entry["path"]] = lfs.get("oid") or entry["oid"]
        match = re.search(r'<([^>]+)>;\s*rel="next"', headers.get("Link", ""))
        url = match.group(1) if match else None
    return files


def file_changes(before: dict[str, str], after: dict[str, str]) -> list[str]:
    lines = []
    for path in sorted(set(before) | set(after)):
        if path not in before:
            lines.append(f"added `{path}`")
        elif path not in after:
            lines.append(f"removed `{path}`")
        elif before[path] != after[path]:
            lines.append(f"changed `{path}`")
    return lines


def check_models(models: list[dict[str, str]]) -> list[Finding]:
    findings = []
    for model in models:
        try:
            findings.extend(check_model(model))
        except urllib.error.HTTPError as error:
            # The Hub answers 401 for a repository that does not exist (or is
            # private) and 404 for a commit it does not have. A deleted
            # repository, or history rewritten past the recorded commit, is
            # exactly what this check exists to report.
            if error.code not in (401, 404):
                raise
            findings.append(
                Finding(
                    f"`{model['upstream']}` or its copy `{model['copy']}` could not be read",
                    [f"The Hub answered {error.code} for {error.url}: the repository or the recorded commit is gone."],
                )
            )
    return findings


def check_model(model: dict[str, str]) -> list[Finding]:
    findings = []
    upstream, copy = model["upstream"], model["copy"]
    head = hub_head(upstream)
    if head != model["upstreamCommit"]:
        changes = file_changes(hub_files(upstream, model["upstreamCommit"]), hub_files(upstream, head))
        findings.append(
            Finding(
                f"`{upstream}` moved from `{model['upstreamCommit'][:12]}` to `{head[:12]}`",
                changes or ["no file content changed (history only)"],
            )
        )
    copy_head = hub_head(copy)
    if copy_head != model["copyCommit"]:
        findings.append(
            Finding(
                f"Pipit's copy `{copy}` is at `{copy_head[:12]}`, not the recorded `{model['copyCommit'][:12]}`",
                ["The files people download changed without a change to scripts/model-mirrors.json."],
            )
        )
    return findings


def exact_pins(manifest: str) -> list[tuple[str, str]]:
    pattern = r'\.package\(url:\s*"https://github\.com/([^"]+?)(?:\.git)?",\s*exact:\s*"([^"]+)"\)'
    return re.findall(pattern, manifest)


def version_key(version: str) -> tuple[int, ...]:
    parts = [int(part) for part in re.findall(r"\d+", version)]
    # 1.1 and 1.1.0 name the same release.
    while parts and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def check_packages(manifest: str) -> list[Finding]:
    headers = {"Accept": "application/vnd.github+json"}
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    findings = []
    for repo, pinned in exact_pins(manifest):
        try:
            body, _ = fetch(f"https://api.github.com/repos/{repo}/releases/latest", headers)
        except urllib.error.HTTPError as error:
            if error.code == 404:  # The project publishes tags but no releases.
                continue
            raise
        release = json.loads(body)
        latest = str(release["tag_name"])
        if version_key(latest) > version_key(pinned):
            findings.append(
                Finding(
                    f"`{repo}` released `{latest}`; Package.swift pins `{pinned}`",
                    [f"Release notes: {release['html_url']}"],
                )
            )
    return findings


def verify(models: list[dict[str, str]]) -> int:
    mismatched = 0
    for model in models:
        upstream = hub_files(model["upstream"], model["upstreamCommit"])
        copy = hub_files(model["copy"], model["copyCommit"])
        for path in NOT_LOADED:
            upstream.pop(path, None)
            copy.pop(path, None)
        changes = file_changes(upstream, copy)
        status = "model files match" if not changes else f"{len(changes)} differences"
        print(f"{model['copy']}: {len(copy)} files, {status}")
        for line in changes:
            print(f"  {line}")
        mismatched += bool(changes)
    return 1 if mismatched else 0


def report(findings: list[Finding]) -> str:
    lines = [
        "The weekly upstream check found changes to models or packages Pipit pins.",
        "A model or speech package change alters transcription or speaker results, so adopt it only "
        "after a benchmark run shows it is at least as good; the comment above each pin in "
        "Package.swift says what its update needs. To adopt a model change, copy the new upstream "
        "files into Pipit's copy and update scripts/model-mirrors.json.",
        "",
    ]
    for finding in findings:
        lines.append(f"### {finding.title}")
        lines.extend(f"- {line}" for line in finding.detail)
        lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--report", type=Path, help="write the Markdown report here")
    parser.add_argument("--verify", action="store_true", help="check each copy against its upstream commit")
    args = parser.parse_args()

    models = json.loads(RECORD.read_text())["models"]
    if args.verify:
        return verify(models)

    findings = check_models(models) + check_packages(PACKAGE_MANIFEST.read_text())
    for finding in findings:
        print(finding.title)
    print(f"{len(findings)} upstream changes across {len(models)} models")
    if args.report:
        args.report.write_text(report(findings) if findings else "")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a") as handle:
            handle.write(f"changed={'true' if findings else 'false'}\n")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (urllib.error.URLError, TimeoutError) as error:
        print(f"upstream check failed: {error}", file=sys.stderr)
        sys.exit(1)
