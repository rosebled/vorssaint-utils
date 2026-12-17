"""Fast-forward the fork's upstream branch and open one review PR; never merge main.

If GitHub refuses to advance that branch, the PR comes straight from upstream.
"""

import argparse
import json
import os
from pathlib import Path
import subprocess
import time
from urllib.parse import urlencode


REPOSITORY = "rosebled/vorssaint-utils"
SOURCE = "vorssaint/vorssaint-utils"
UPSTREAM_BRANCH = "rosebled:upstream"
DIRECT_BRANCH = "vorssaint:main"
STATUS_CONTEXT = "Upstream merge check"
BODY = """## Upstream Vorssaint updates

This PR tracks the original repository's `main` branch. New upstream commits
are added to this same PR by the daily **Sync upstream** workflow.

Before merging:
- Review changes alongside our volume indicator and panel customizations.
- Check the Upstream merge check status; it reports merge conflicts with main.
- Approve CI workflows if requested and review their results before merging.
- Resolve any merge conflicts and test the resulting app.
- Use **Create a merge commit** to preserve shared upstream history; avoid squash
  or rebase merging these sync PRs.

This automation does not merge the PR, rebuild the local app, or update your Mac.
"""


class RequestFailed(RuntimeError):
    """GitHub refused a request; the message is its own explanation."""


def api(method, endpoint, payload=None):
    command = ["gh", "api", "--method", method, endpoint]
    if payload is not None:
        command += ["--input", "-"]
    result = subprocess.run(
        command, input=json.dumps(payload) if payload is not None else None,
        text=True, capture_output=True,
    )
    if result.returncode:
        raise RequestFailed(f"{method} {endpoint}: {result.stderr.strip()} {result.stdout.strip()}")
    return json.loads(result.stdout)


def open_pull(request, head):
    query = urlencode({"state": "open", "base": "main", "head": head})
    pulls = request("GET", f"repos/{REPOSITORY}/pulls?{query}")
    return pulls[0] if pulls else None


def sync(request=api, dry_run=False):
    head = "upstream"
    source_sha = request("GET", f"repos/{SOURCE}/git/ref/heads/main")["object"]["sha"]
    current_sha = request("GET", f"repos/{REPOSITORY}/git/ref/heads/upstream")["object"]["sha"]
    if source_sha != current_sha:
        relation = request("GET", f"repos/{REPOSITORY}/compare/{current_sha}...{source_sha}")
        if relation["status"] != "ahead":
            raise RuntimeError("upstream has diverged or is ahead of the source; refusing to overwrite it.")
        if not dry_run:
            # GitHub rejects non-fast-forward changes even if the branch moves
            # between our comparison and update. No force push is permitted.
            try:
                request("PATCH", f"repos/{REPOSITORY}/git/refs/heads/upstream",
                        {"sha": source_sha, "force": False})
            except RequestFailed as error:
                # The built-in token may not push commits that change workflow
                # files. A PR straight from the source needs no push at all.
                # Any other failure, such as a branch that moved, still stops.
                if "(HTTP 403)" not in str(error):
                    raise
                print(f"Could not advance upstream, using {DIRECT_BRANCH} instead. {error}")
                head = DIRECT_BRANCH
        if dry_run or head == "upstream":
            print(f"{'Would sync' if dry_run else 'Synced'} upstream to {source_sha}.")

    comparison = request("GET", f"repos/{REPOSITORY}/compare/main...{source_sha}")
    if comparison["ahead_by"] == 0:
        return "Your customized main already contains all upstream commits. No PR needed.", None, None

    # A direct PR follows the source by itself, so it stays the one to review
    # until it is merged. Otherwise a blocked run needs a new one: an open PR
    # from the fork's branch cannot receive the refused commits.
    # Its head can already be newer than the commit read above.
    existing = open_pull(request, DIRECT_BRANCH)
    if existing:
        source_sha = existing["head"]["sha"]
    if not existing and head == "upstream":
        existing = open_pull(request, UPSTREAM_BRANCH)
    if existing:
        return (f"Update PR is tracking upstream: {existing['html_url']}",
                None if dry_run else existing["number"], None if dry_run else source_sha)
    if dry_run:
        return f"Would open an update PR with {comparison['ahead_by']} upstream commits.", None, None
    pull = request("POST", f"repos/{REPOSITORY}/pulls", {
        "title": "Sync upstream Vorssaint updates", "base": "main",
        "head": head, "body": BODY,
        # GitHub rejects a PR from the source that offers edits to its branch.
        "maintainer_can_modify": head != DIRECT_BRANCH,
    })
    if head == DIRECT_BRANCH:
        source_sha = pull["head"]["sha"]
    return f"Created update PR: {pull['html_url']}", pull["number"], source_sha


def merge_commit(request, number, head_sha, attempts=24, wait=5):
    """Return GitHub's test merge of the PR into main, or None if it conflicts."""
    for _ in range(attempts):
        pull = request("GET", f"repos/{REPOSITORY}/pulls/{number}")
        if pull["head"]["sha"] == head_sha and pull["mergeable"] is not None:
            return pull["merge_commit_sha"] if pull["mergeable"] else None
        time.sleep(wait)
    raise RuntimeError("GitHub did not compute the PR's test merge in time.")


def report_conflicts(request, number, head_sha):
    """Post whether the PR merges cleanly into main, only when that changes."""
    merge_sha = merge_commit(request, number, head_sha)
    state, description = (("success", "Merges cleanly into main") if merge_sha
                          else ("failure", "Merge conflicts with main; resolve them before merging"))
    statuses = request("GET", f"repos/{REPOSITORY}/commits/{head_sha}/status")["statuses"]
    current = next((status for status in statuses if status["context"] == STATUS_CONTEXT), None)
    if not current or current["state"] != state:
        request("POST", f"repos/{REPOSITORY}/statuses/{head_sha}", {
            "state": state, "context": STATUS_CONTEXT, "description": description,
        })
    return description


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true", help="Inspect GitHub without changing anything")
    args = parser.parse_args()
    result, number, head_sha = sync(dry_run=args.dry_run)
    if number and not args.dry_run:
        result += f" {report_conflicts(api, number, head_sha)}."
    print(result)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
            summary.write(result + "\n")
