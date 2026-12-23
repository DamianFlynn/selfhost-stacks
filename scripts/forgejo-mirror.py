#!/usr/bin/env python3
"""Create Forgejo pull mirrors from a repository catalogue.

Reads a catalogue (JSON list of {org, repo, host, remote}), maps each entry to an HTTPS clone
URL, and asks Forgejo to create a private pull mirror for it. Default is a DRY RUN that only
checks each upstream is readable; pass --apply to create. Existing mirrors are left alone, so
the script is safe to re-run.

Credentials come from the environment only (CONVENTIONS rule 7: never argv, never this repo):
  FORGEJO_URL, FORGEJO_API_TOKEN      the Forgejo instance and an API token
  GITHUB_TOKEN                        used for every github.com upstream
  ADO_<ORG>_PAT                       one per Azure DevOps organisation, ORG upper-cased with
                                      non-alphanumerics as "_", e.g. ADO_FJORDKRAFT_PAT
Forgejo stores the upstream credential in its own database to run the periodic sync.

Exit status: 0 when every mirrorable entry is created or already present, 1 otherwise
("could not look" counts as a failure, never as a skip).
"""
import argparse, base64, json, os, re, sys, urllib.error, urllib.request


def http(method, url, headers, body=None, timeout=600):
    req = urllib.request.Request(url, method=method, headers=headers,
                                 data=json.dumps(body).encode() if body is not None else None)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except Exception:
            return e.code, None
    except Exception as e:  # network failure: could not look
        return 0, {"message": type(e).__name__}


def upstream(entry):
    """Return (kind, https_url, ado_org) or (None, reason, None)."""
    remote = entry.get("remote") or ""
    m = re.match(r"(?:git@github\.com:|https://github\.com/)([^/]+)/(.+?)(?:\.git)?$", remote)
    if m:
        return "github", f"https://github.com/{m.group(1)}/{m.group(2)}.git", None
    m = re.match(r"git@ssh\.dev\.azure\.com:v3/([^/]+)/([^/]+)/(.+)$", remote)
    if not m:
        m = re.match(r"https://(?:[^@/]+@)?dev\.azure\.com/([^/]+)/([^/]+)/_git/(.+)$", remote)
    if m:
        return "ado", f"https://dev.azure.com/{m.group(1)}/{m.group(2)}/_git/{m.group(3)}", m.group(1)
    return None, f"no usable remote (host={entry.get('host')})", None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("catalogue")
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--only", help="regex on org/repo")
    ap.add_argument("--interval", default="8h")
    a = ap.parse_args()

    fj = os.environ["FORGEJO_URL"].rstrip("/")
    fh = {"Authorization": "token " + os.environ["FORGEJO_API_TOKEN"], "Content-Type": "application/json"}
    gh = os.environ.get("GITHUB_TOKEN", "")

    st, me = http("GET", fj + "/api/v1/user", fh, timeout=30)
    if st != 200:
        if a.apply:
            sys.exit(f"forgejo: cannot authenticate ({st}: {(me or {}).get('message')})")
        print(f"forgejo: not usable yet ({st}: {(me or {}).get('message')}); upstream checks only")
        me = None
    login = me["login"] if me else None

    entries = json.load(open(a.catalogue))
    counts = {"created": 0, "present": 0, "readable": 0, "skipped": 0, "failed": 0}
    orgs_done = set()
    for e in sorted(entries, key=lambda x: (x["org"].lower(), x["repo"].lower())):
        name = f"{e['org']}/{e['repo']}"
        if a.only and not re.search(a.only, name):
            continue
        kind, url, ado_org = upstream(e)
        if not kind:
            counts["skipped"] += 1; print(f"SKIP     {name}: {url}"); continue
        if kind == "github":
            if not gh:
                counts["failed"] += 1; print(f"FAIL     {name}: GITHUB_TOKEN not set"); continue
            user, secret = "x-access-token", gh
            api = url.replace("https://github.com/", "https://api.github.com/repos/")[:-4]
            st, _ = http("GET", api, {"Authorization": "Bearer " + gh, "User-Agent": "forgejo-mirror"}, timeout=30)
        else:
            var = "ADO_" + re.sub(r"[^A-Za-z0-9]", "_", ado_org).upper() + "_PAT"
            secret = os.environ.get(var, "")
            if not secret:
                counts["failed"] += 1; print(f"FAIL     {name}: {var} not set"); continue
            user = "pat"
            basic = base64.b64encode((":" + secret).encode()).decode()
            org, proj, repo = re.match(r"https://dev\.azure\.com/([^/]+)/([^/]+)/_git/(.+)$", url).groups()
            st, _ = http("GET", f"https://dev.azure.com/{org}/{proj}/_apis/git/repositories/{repo}?api-version=7.1",
                         {"Authorization": "Basic " + basic}, timeout=30)
        if st != 200:
            counts["failed"] += 1; print(f"FAIL     {name}: upstream not readable ({st or 'no response'})"); continue

        owner = e["org"].lower()
        target_owner = login if (login and owner == login.lower()) else owner
        if not a.apply or me is None:
            counts["readable"] += 1; print(f"READABLE {name} -> {target_owner}/{e['repo']}"); continue

        if target_owner != login and target_owner not in orgs_done:
            st, _ = http("GET", f"{fj}/api/v1/orgs/{target_owner}", fh, timeout=30)
            if st == 404:
                st, b = http("POST", f"{fj}/api/v1/orgs", fh, {"username": target_owner, "visibility": "private"}, timeout=30)
                if st not in (200, 201):
                    counts["failed"] += 1; print(f"FAIL     {name}: cannot create org ({st})"); continue
            orgs_done.add(target_owner)
        st, _ = http("GET", f"{fj}/api/v1/repos/{target_owner}/{e['repo']}", fh, timeout=30)
        if st == 200:
            counts["present"] += 1; print(f"PRESENT  {name}"); continue
        st, b = http("POST", f"{fj}/api/v1/repos/migrate", fh, {
            "clone_addr": url, "auth_username": user, "auth_password": secret, "service": "git",
            "mirror": True, "mirror_interval": a.interval, "private": True,
            "repo_owner": target_owner, "repo_name": e["repo"],
            "description": "Mirror of " + re.sub(r"^https://", "", url)})
        if st in (200, 201):
            counts["created"] += 1; print(f"CREATED  {name} -> {target_owner}/{e['repo']}")
        else:
            counts["failed"] += 1; print(f"FAIL     {name}: migrate {st}: {str((b or {}).get('message'))[:120]}")

    print("summary: " + " ".join(f"{k}={v}" for k, v in counts.items()))
    sys.exit(1 if counts["failed"] else 0)


if __name__ == "__main__":
    main()
