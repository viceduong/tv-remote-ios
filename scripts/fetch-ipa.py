#!/usr/bin/env python3
"""Fetch the unsigned .ipa that CI built, without installing the GitHub CLI.

    ./scripts/fetch-ipa.py                 # the run for HEAD on origin/main
    ./scripts/fetch-ipa.py --run 47636464442
    ./scripts/fetch-ipa.py --sha b94f8af --branch main --out dist/TVRemote.ipa

Waits for the run, follows it to completion, then downloads the `TVRemote-ipa` artifact and
extracts `TVRemote.ipa` from it. Exits non-zero if the job that produced the artifact did not
succeed, or if the artifact is missing.

The gate is on that job, not on the run. A run's conclusion is the *and* of every job, and the
simulator job fails for reasons a build cannot fix (no iOS runtime on a fresh runner), so
gating on the run would withhold a good `.ipa` because a different job never got to work. A
failing sibling job is reported as a note instead -- shipping ignores it, nobody is allowed
to think the tests passed.

The run is pinned to a commit (HEAD unless `--sha` says otherwise) rather than taking the
newest. GitHub needs a few seconds to create a run for a push, so "newest run on the branch"
right after `git push` is routinely the *previous* commit's run: it succeeds, downloads
cleanly, and ships a build of code that was never pushed.

The token comes from git's credential helper, the same one `git push` uses, so there is no
second place to keep a secret. Only `repo` scope is needed -- no `workflow` scope, because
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
FIND_POLL_SECONDS = 10
FIND_TIMEOUT_MINUTES = 3
DEFAULT_TIMEOUT_MINUTES = 45
ARTIFACT = "TVRemote-ipa"
BUILD_JOB = "Unsigned .ipa"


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
    die("no github.com credential found -- run `git push` once to store one")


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
        rejects with a 401 -- so the redirect is handled by hand and fetched unsigned.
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


def head_sha() -> str | None:
    """The commit this checkout is on, or None outside a repository."""
    try:
        result = subprocess.run(
            ["git", "rev-parse", "HEAD"], capture_output=True, text=True, check=True
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    return result.stdout.strip() or None


def same_commit(left: str, right: str) -> bool:
    """Compare commits, tolerating an abbreviated sha on either side."""
    shorter = min(len(left), len(right))
    return shorter >= 7 and left[:shorter] == right[:shorter]


def find_run(api: GitHub, branch: str, sha: str | None) -> dict:
    """The build-ipa run for `sha`, waiting for GitHub to create it if it is not there yet.

    With no sha, the newest run wins -- which is only safe when nothing was just pushed.
    """
    deadline = time.time() + FIND_TIMEOUT_MINUTES * 60
    while True:
        runs = [
            run
            for run in api.get(f"/actions/runs?branch={branch}&per_page=20")["workflow_runs"]
            if run["name"].startswith("build-ipa")
        ]
        if sha is None:
            if runs:
                return runs[0]
            die(f"no build-ipa run found on branch {branch} -- has it been pushed?")
        for run in runs:
            if same_commit(run["head_sha"], sha):
                return run
        if time.time() >= deadline:
            die(f"no build-ipa run for {sha[:7]} on {branch} -- was that commit pushed?")
        print(f"waiting for CI to pick up {sha[:7]}")
        time.sleep(FIND_POLL_SECONDS)


def jobs(api: GitHub, run_id: int) -> list[dict]:
    return api.get(f"/actions/runs/{run_id}/jobs")["jobs"]


def watch(api: GitHub, run_id: int, timeout_minutes: int) -> dict:
    """Follow the run, printing each job's status change. Returns the finished run."""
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
            return run

        time.sleep(POLL_SECONDS)

    die(f"run {run_id} did not finish within {timeout_minutes} minutes")


def gate(jobs_all: list[dict], required: str) -> None:
    """Expose the artifact only when the job that produced it succeeded.

    The run's own conclusion is the *and* of every job, and the simulator job is an
    independent signal that fails for reasons the build cannot fix -- there is no iOS
    runtime on the runner, so it never even compiles the tests. Gating on the run would
    withhold a perfectly good .ipa because a different job never started work.
    """

    producer = next((job for job in jobs_all if job["name"] == required), None)
    if producer is None:
        die(f"no job named '{required}' in this run (jobs: {', '.join(j['name'] for j in jobs_all)})")
    if producer["conclusion"] != "success":
        die(f"the '{required}' job finished as {producer['conclusion']} -- no artifact to ship")

    for job in jobs_all:
        if job["name"] == required or job["conclusion"] in ("success", "skipped"):
            continue
        print(
            f"note: '{job['name']}' finished as {job['conclusion']} -- this .ipa is that job's "
            "unverified; run scripts/watch-ci.py for its log",
            file=sys.stderr,
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("REPO", "viceduong/tv-remote-ios"))
    parser.add_argument("--branch", default="main")
    parser.add_argument("--run", type=int, help="run id; default is the one for --sha")
    parser.add_argument("--sha", help="commit to fetch the run for; default is HEAD")
    parser.add_argument("--out", type=Path, default=Path("dist/TVRemote.ipa"))
    parser.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT_MINUTES, metavar="MINUTES")
    parser.add_argument("--no-watch", action="store_true", help="fail fast if the run is unfinished")
    parser.add_argument(
        "--job", default=BUILD_JOB, help=f"job that must succeed to ship its artifact (default: {BUILD_JOB})"
    )
    args = parser.parse_args()

    api = GitHub(args.repo, github_token())
    sha = args.sha or head_sha()
    run = api.get(f"/actions/runs/{args.run}") if args.run else find_run(api, args.branch, sha)
    run_id = run["id"]

    print(f"run {run_id} on {args.repo} at {run['head_sha'][:7]}")
    if sha and not same_commit(run["head_sha"], sha):
        print(f"warning: this run built {run['head_sha'][:7]}, not {sha[:7]}", file=sys.stderr)

    if args.no_watch:
        if run["status"] != "completed":
            die(f"run is {run['status']}; drop --no-watch to wait for it")
    else:
        run = watch(api, run_id, args.timeout)
    gate(jobs(api, run_id), args.job)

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
