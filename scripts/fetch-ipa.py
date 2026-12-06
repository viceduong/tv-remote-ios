#!/usr/bin/env python3
"""Fetch the unsigned .ipa that CI built, without installing the GitHub CLI.

    ./scripts/fetch-ipa.py                 # newest build-ipa run on origin/main
    ./scripts/fetch-ipa.py --run 47636464442
    ./scripts/fetch-ipa.py --branch main --out dist/TVRemote.ipa

Watches the run to completion, then downloads the `TVRemote-ipa` artifact and extracts
`TVRemote.ipa` from it. Exits non-zero if the run failed or the artifact is missing.

The token comes from git's credential helper, the same one `git push` uses, so there is no
second place to keep a secret. Only `repo` scope is needed â€” no `workflow` scope, because
this never triggers a run, only reads one.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

POLL_SECONDS = 20
DEFAULT_TIMEOUT_MINUTES = 45
ARTIFACT = "TVRemote-ipa"


def die(message: str):
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(1)


def github_token() -> str:
    """Ask git for the credential it already stores for github.com."""
    result = subprocess.run(
        ["git", "credential", "fill"],
        input="protocol=https\nhost=github.com\n\n",
        capture_output=True,
        text=True,
        check=True,
    )
    for line in result.stdout.splitlines():
        if line.startswith("password="):
            return line[len("password="):]
    die("no github.com credential found â€” run `git push` once to store one")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Surface a 3xx instead of following it.

    The artifact endpoint answers with a 302 to signed blob storage, and urllib forwards the
    Authorization header across the redirect — which the blob host rejects with a 401. Nothing
    under /repos/... legitimately redirects, so refusing them everywhere is the safe default.
    """

    def redirect_request(self, *args, **kwargs):
        return None


class GitHub:
    def __init__(self, repo: str, token: str) -> None:
        self.repo = repo
        self.token = token
        self._opener = urllib.request.build_opener(NoRedirect)

    def _request(self, path: str, *, method: str = "GET", body: dict | None = None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(
            f"https://api.github.com/repos/{self.repo}{path}",
            data=data,
            method=method,
            headers={
                "Authorization": f"Bearer {self.token}",
                "Accept": "application/vnd.github+json",
                "User-Agent": "tvremote-fetch-ipa",
                **({"Content-Type": "application/json"} if data else {}),
            },
        )
        return self._opener.open(request)

    def get(self, path: str) -> dict:
        with self._request(path) as response:
            return json.load(response)

    def download_artifact(self, artifact_id: int, destination: Path) -> None:
        """The API answers with a 302 to signed blob storage.

        urllib would follow it and forward our Authorization header, which the blob host
        rejects with a 401 â€” so the redirect is handled by hand and fetched unsigned.
        """

        try:
            self._request(f"/actions/artifacts/{artifact_id}/zip")
            die("expected the artifact endpoint to redirect")
        except urllib.error.HTTPError as error:
            if error.code not in (301, 302, 303, 307, 308):
                raise
            location = error.headers["Location"]

        with urllib.request.urlopen(
            urllib.request.Request(location, headers={"User-Agent": "tvremote-fetch-ipa"})
        ) as response:
            destination.write_bytes(response.read())


def newest_run_id(api: GitHub, branch: str) -> int:
    payload = api.get(f"/actions/runs?branch={branch}&per_page=10")
    for run in payload["workflow_runs"]:
        if run["name"].startswith("build-ipa"):
            return run["id"]
    die(f"no build-ipa run found on branch {branch} â€” has it been pushed?")


def watch(api: GitHub, run_id: int, timeout_minutes: int) -> str:
    """Follow the run, printing each job's status change. Returns the conclusion."""
    reported: dict[str, tuple] = {}
    deadline = time.time() + timeout_minutes * 60

    while time.time() < deadline:
        run = api.get(f"/actions/runs/{run_id}")
        for job in api.get(f"/actions/runs/{run_id}/jobs")["jobs"]:
            state = (job["status"], job["conclusion"])
            if reported.get(job["name"]) == state:
                continue
            reported[job["name"]] = state
            suffix = f" -> {job['conclusion']}" if job["conclusion"] else ""
            print(f"[{time.strftime('%H:%M:%S')}] {job['name']}: {job['status']}{suffix}")
            if job["conclusion"] not in (None, "success"):
                for step in job.get("steps") or []:
                    if step["conclusion"] not in (None, "success", "skipped"):
                        print(f"    failed step: {step['name']} [{step['conclusion']}]")

        if run["status"] == "completed":
            print(f"run {run['conclusion']}  {run['html_url']}")
            return run["conclusion"]

        time.sleep(POLL_SECONDS)

    die(f"run {run_id} did not finish within {timeout_minutes} minutes")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("REPO", "viceduong/tv-remote-ios"))
    parser.add_argument("--branch", default="main")
    parser.add_argument("--run", type=int, help="run id; default is the newest on the branch")
    parser.add_argument("--out", type=Path, default=Path("dist/TVRemote.ipa"))
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT_MINUTES, metavar="MINUTES")
    parser.add_argument("--no-watch", action="store_true", help="fail fast if the run is unfinished")
    args = parser.parse_args()

    api = GitHub(args.repo, github_token())
    run_id = args.run or newest_run_id(api, args.branch)
    print(f"run {run_id} on {args.repo}")

    conclusion = api.get(f"/actions/runs/{run_id}")["conclusion"]
    if args.no_watch:
        if conclusion != "success":
            die(f"run is {conclusion or 'still running'}; drop --no-watch to wait for it")
    else:
        conclusion = watch(api, run_id, args.timeout)
    if conclusion != "success":
        die(f"the build job finished as {conclusion} â€” the artifact is not worth shipping")

    artifacts = api.get(f"/actions/runs/{run_id}/artifacts")["artifacts"]
    artifact = next((a for a in artifacts if a["name"] == ARTIFACT), None)
    if artifact is None:
        die(f"run {run_id} has no '{ARTIFACT}' artifact (expired, or the build step failed)")
    if artifact["expired"]:
        die(f"artifact {ARTIFACT} has expired (retention is 30 days)")

    args.out.parent.mkdir(parents=True, exist_ok=True)
    archive = args.out.with_suffix(".artifact.zip")
    print(f"downloading {ARTIFACT} ({artifact['size_in_bytes'] / 1024:.0f} KB)")
    api.download_artifact(artifact["id"], archive)

    with zipfile.ZipFile(archive) as bundle:
        members = [n for n in bundle.namelist() if n.lower().endswith(".ipa")]
        if not members:
            die(f"{archive} contains no .ipa")
        with bundle.open(members[0]) as source:
            args.out.write_bytes(source.read())
    archive.unlink()

    print(f"wrote {args.out} ({args.out.stat().st_size / 1024:.0f} KB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
