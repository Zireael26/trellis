#!/usr/bin/env bash
# Fake gh and GitHub for the merge queue, trellis merge and nightly bats.
# install_fake_gh writes $SANDBOX/bin/gh. State lives in $SANDBOX/gh:
#   pr-<n>.json      {state, isDraft, baseRefName, headRefName, labels, mergeCommit}
#   statuses.jsonl   one posted commit status per line, oldest first
#   calls.log        every invocation
# The fake reads PR heads from refs/pull/<n>/head in $FAKE_REMOTE, refuses a
# status on a commit the remote does not have (as GitHub does), and (with
# FAKE_MERGED_ON_PUSH=1) reports an open PR as MERGED once its head is
# reachable from the default branch, as GitHub does after a push.

install_fake_gh() {
  mkdir -p "$SANDBOX/bin" "$SANDBOX/gh"
  : > "$SANDBOX/gh/statuses.jsonl"
  : > "$SANDBOX/gh/calls.log"
  cat > "$SANDBOX/bin/gh" <<'SH'
#!/usr/bin/env bash
exec python3 -I "$SANDBOX/fake-gh.py" "$@"
SH
  cat > "$SANDBOX/fake-gh.py" <<'PY'
import datetime, json, os, subprocess, sys, tempfile

S = os.path.join(os.environ["SANDBOX"], "gh")
REMOTE = os.environ.get("FAKE_REMOTE", "")
NWO = os.environ.get("FAKE_NWO", "acme/widget")
DEFAULT = os.environ.get("FAKE_DEFAULT", "main")
POSTER = os.environ.get("FAKE_POSTER", "laptop-bot")
args = sys.argv[1:]
with open(os.path.join(S, "calls.log"), "a") as fh:
    fh.write(json.dumps(args) + "\n")
with open(os.path.join(S, "env.log"), "a") as fh:
    fh.write(json.dumps({k: os.environ.get(k) for k in ("SSH_AUTH_SOCK", "TRELLIS_VERIFIED_SSH_AUTH_SOCK")}) + "\n")

def git(*a, cwd=None):
    return subprocess.run(["git", *a], cwd=cwd, capture_output=True, text=True)

def rev(ref):
    r = git("--git-dir", REMOTE, "rev-parse", "--verify", "-q", ref + "^{commit}")
    return r.stdout.strip() if r.returncode == 0 else ""

def pr_path(n):
    return os.path.join(S, f"pr-{n}.json")

def load_pr(n):
    with open(pr_path(n)) as fh:
        d = json.load(fh)
    d["headRefOid"] = d.get("headRefOid") or rev(f"refs/pull/{n}/head")
    d["number"] = int(n)
    if d.get("state") == "OPEN" and os.environ.get("FAKE_MERGED_ON_PUSH") == "1" and d["headRefOid"]:
        tip = rev(f"refs/heads/{DEFAULT}")
        if tip and git("--git-dir", REMOTE, "merge-base", "--is-ancestor", d["headRefOid"], tip).returncode == 0:
            d["state"] = "MERGED"
            d.setdefault("mergeCommit", {"oid": tip})
    return d

def save_pr(n, d):
    keep = {k: d[k] for k in ("state", "isDraft", "baseRefName", "headRefName", "labels", "mergeCommit", "events") if k in d}
    with open(pr_path(n), "w") as fh:
        json.dump(keep, fh)

def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

def emit(obj, jq):
    text = json.dumps(obj)
    if jq:
        r = subprocess.run(["jq", "-r", jq], input=text, capture_output=True, text=True)
        sys.stdout.write(r.stdout)
        sys.exit(r.returncode)
    print(text)
    sys.exit(0)

def opt(name):
    if name in args:
        return args[args.index(name) + 1]
    return None

def fields():
    out, i = {}, 0
    while i < len(args):
        if args[i] in ("-f", "-F", "--field", "--raw-field"):
            k, _, v = args[i + 1].partition("=")
            out[k] = v
            i += 2
        else:
            i += 1
    return out

def do_merge(n, want_head):
    d = load_pr(n)
    if d["state"] != "OPEN" or (want_head and d["headRefOid"] != want_head):
        print("409 head moved or PR not open", file=sys.stderr)
        sys.exit(1)
    work = tempfile.mkdtemp(dir=os.environ["SANDBOX"])
    git("clone", "-q", "-b", DEFAULT, REMOTE, work)
    git("fetch", "-q", "origin", f"+refs/pull/{n}/head:refs/pr", cwd=work)
    if git("merge", "--no-ff", "-q", "-m", f"Merge pull request #{n} from {d.get('headRefName')}", "refs/pr", cwd=work).returncode:
        sys.exit(1)
    sha = git("rev-parse", "HEAD", cwd=work).stdout.strip()
    git("push", "-q", "origin", f"HEAD:refs/heads/{DEFAULT}", cwd=work)
    d["state"] = "MERGED"
    d["mergeCommit"] = {"oid": sha}
    save_pr(n, d)
    return sha

jq = opt("--jq")
if args[:2] == ["repo", "view"]:
    emit({"nameWithOwner": NWO, "defaultBranchRef": {"name": DEFAULT}}, jq)
if args[:2] == ["pr", "view"]:
    emit(load_pr(args[2]), jq)
if args[:2] == ["pr", "edit"]:
    n, d = args[2], load_pr(args[2])
    names = [l["name"] for l in d.get("labels", [])]
    if opt("--add-label"):
        if os.environ.get("FAKE_NO_LABEL") == "1" and not os.path.exists(os.path.join(S, "label-created")):
            sys.exit(1)
        names.append(opt("--add-label"))
        d.setdefault("events", []).append({"event": "labeled", "label": {"name": opt("--add-label")}, "created_at": now()})
    if opt("--remove-label"):
        names = [x for x in names if x != opt("--remove-label")]
    d["labels"] = [{"name": x} for x in dict.fromkeys(names)]
    save_pr(n, d)
    sys.exit(0)
if args[:2] == ["label", "create"]:
    open(os.path.join(S, "label-created"), "w").close()
    sys.exit(0)
if args[:2] == ["pr", "merge"]:
    do_merge(args[2], opt("--match-head-commit"))
    sys.exit(0)
if args[:2] == ["pr", "list"]:
    head = opt("--head")
    prs = []
    for name in sorted(os.listdir(S)):
        if name.startswith("pr-") and name.endswith(".json"):
            d = load_pr(name[3:-5])
            if d["state"] == "OPEN" and (head is None or d.get("headRefName") == head):
                prs.append(d)
    emit(prs, jq)
if args[:2] == ["pr", "create"]:
    with open(os.path.join(S, "created-prs.log"), "a") as fh:
        fh.write(json.dumps({"base": opt("--base"), "head": opt("--head"), "title": opt("--title"), "body": opt("--body")}) + "\n")
    print(f"https://github.com/{NWO}/pull/99")
    sys.exit(0)
if args[0] == "api":
    method = opt("-X") or opt("--method") or ("POST" if fields() else "GET")
    endpoint = next(a for a in args[1:] if "/" in a and not a.startswith("-") and "=" not in a)
    endpoint = endpoint.replace("{owner}/{repo}", NWO)
    parts = endpoint.split("/")
    if method == "POST" and parts[-2] == "statuses":
        if not rev(parts[-1]):
            print("422 No commit found for SHA: " + parts[-1], file=sys.stderr)
            sys.exit(1)
        f = fields()
        with open(os.path.join(S, "statuses.jsonl"), "a") as fh:
            fh.write(json.dumps({"sha": parts[-1], "state": f.get("state"), "context": f.get("context"),
                                 "description": f.get("description"), "creator": {"login": POSTER},
                                 "created_at": now()}) + "\n")
        print("{}")
        sys.exit(0)
    if method == "GET" and parts[-1] == "statuses" and parts[-3] == "commits":
        sha = parts[-2]
        rows = [json.loads(l) for l in open(os.path.join(S, "statuses.jsonl")) if l.strip()]
        rows = [r for r in rows if r["sha"] == sha][::-1]
        size = int(os.environ.get("FAKE_PAGE_SIZE", "100"))
        pages = [rows[i:i + size] for i in range(0, len(rows), size)] or [[]]
        if "--paginate" not in args:
            pages = pages[:1]
        for page in pages:
            if jq:
                subprocess.run(["jq", "-r", jq], input=json.dumps(page), text=True)
            else:
                print(json.dumps(page))
        sys.exit(0)
    if method == "GET" and parts[-1] == "events" and parts[-3] == "issues":
        print(json.dumps(load_pr(parts[-2]).get("events", [])))
        sys.exit(0)
    if method == "PUT" and parts[-1] == "merge" and parts[-3] == "pulls":
        sha = do_merge(parts[-2], fields().get("sha"))
        print(json.dumps({"sha": sha, "merged": True}))
        sys.exit(0)
print("fake gh: unhandled " + json.dumps(args), file=sys.stderr)
sys.exit(1)
PY
  chmod +x "$SANDBOX/bin/gh"
}

# fake_pr <n> [key=value ...]: write PR <n>'s metadata (labels as a comma list).
fake_pr() {
  local n="$1"
  shift
  python3 -I -c '
import json, sys
path, kv = sys.argv[1], sys.argv[2:]
d = {"state": "OPEN", "isDraft": False, "baseRefName": "main", "headRefName": "feat/x", "labels": []}
for item in kv:
    k, _, v = item.partition("=")
    if k == "labels":
        d[k] = [{"name": x} for x in v.split(",") if x]
        d["events"] = [{"event": "labeled", "label": {"name": x}, "created_at": "2026-01-01T00:00:00Z"} for x in v.split(",") if x]
    elif k == "isDraft":
        d[k] = v == "true"
    else:
        d[k] = v
json.dump(d, open(path, "w"))
' "$SANDBOX/gh/pr-$n.json" "$@"
}

# init_merge_remote [default] [split]: a bare remote and a clone whose
# process-gate config at the default tip sets PROCESS_GATE_SPLIT=<split> and
# the status poster laptop-bot.
init_merge_remote() {
  local def="${1:-main}" split="${2:-1}"
  REMOTE="$SANDBOX/remote.git"
  CLONE="$SANDBOX/clone"
  git init -q --bare -b "$def" "$REMOTE"
  git clone -q "$REMOTE" "$CLONE" 2>/dev/null
  git -C "$CLONE" checkout -q -b "$def"
  mkdir -p "$CLONE/.claude/skills/process-gate-local"
  cat > "$CLONE/.claude/skills/process-gate-local/local.config.sh" <<EOF
PROCESS_GATE_STACK_PROFILE=n-a
PROCESS_GATE_TYPECHECK_CMD=:
PROCESS_GATE_LINT_CMD=:
PROCESS_GATE_TEST_CMD=:
PROCESS_GATE_SPLIT=$split
PROCESS_GATE_STATUS_POSTER=laptop-bot
EOF
  printf 'init\n' > "$CLONE/README.md"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: initial commit"
  git -C "$CLONE" push -q -u origin "$def"
  git -C "$REMOTE" symbolic-ref HEAD "refs/heads/$def"
  export FAKE_REMOTE="$REMOTE" FAKE_DEFAULT="$def"
}

# push_pr <n> <file> <content> [branch]: commit on a branch off the default
# tip and publish it as refs/pull/<n>/head; prints the head SHA.
push_pr() {
  local n="$1" path="$2" content="$3" branch="${4:-feat/pr-$1}"
  git -C "$CLONE" checkout -q -B "$branch" "origin/$FAKE_DEFAULT"
  printf '%s\n' "$content" > "$CLONE/$path"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "feat: pr $n"
  git -C "$CLONE" push -q -f origin "HEAD:refs/pull/$n/head"
  git -C "$CLONE" rev-parse HEAD
}

# advance_default <file> <content>: land an unrelated commit on the default branch.
advance_default() {
  git -C "$CLONE" fetch -q origin
  git -C "$CLONE" checkout -q -B "$FAKE_DEFAULT" "origin/$FAKE_DEFAULT"
  printf '%s\n' "$2" > "$CLONE/$1"
  git -C "$CLONE" add -A
  git -C "$CLONE" commit -qm "chore: advance default"
  git -C "$CLONE" push -q origin "$FAKE_DEFAULT"
}

# stub_gate <path> <mode> <rc> [overall]: a run-all.sh stand-in printing a verdict.
stub_gate() {
  local path="$1" mode="$2" rc="$3" overall="${4:-}"
  if [ -z "$overall" ]; then
    case "$mode:$rc" in
      checks:0) overall=CHECKS ;;
      review:0) overall=REVIEW ;;
      merge:0) overall=MERGEABLE ;;
      *) overall=BLOCKED ;;
    esac
  fi
  cat > "$path" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$SANDBOX/gate-calls.log"
cat <<OUT
## process-gate verdict (mode=$mode)

PR hygiene:        pass
Secrets:           pass
Bypass markers:    pass
Tests & coverage:  pass — full
Docs discipline:   pass
Stack profile:     n/a
Security (diff):   pass
Anti-slop:         n/a
Review:            pass

Overall: $overall

Tests: full
Security: MERGEABLE
OUT
exit $rc
EOF
  chmod +x "$path"
}
