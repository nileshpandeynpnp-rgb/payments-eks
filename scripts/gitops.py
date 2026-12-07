#!/usr/bin/env python3
"""Blue-green release state, kept in Git for Argo CD.

Argo CD applies whatever is in k8s/. This tool is the only thing that changes the
release-related lines there, so every release, promotion and rollback is one Git commit.

  k8s/release-state.json         who is live, which version each colour runs (source of truth)
  k8s/kustomization.yaml         images: block (ECR image + tag for web, blue, green, redis, busybox)
  k8s/payments-api-services.yaml live Service -> live colour, preview Service -> idle colour

All images live in ONE ECR repository, told apart by tag:
  api-<version>, web-<version>, redis-7.4-alpine, busybox-1.37

Commands
  show                        print the current state
  deploy --version 1.1.0-abc1234
                              first release: put it on BOTH colours and make blue live;
                              afterwards: put it on the IDLE colour only (customers unaffected)
  promote                     move customers to the idle colour (it becomes live)
  rollback                    move customers back to the previous version
"""
import argparse
import json
import os
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPLOY = ROOT / "k8s"
STATE = DEPLOY / "release-state.json"
KUSTOMIZATION = DEPLOY / "kustomization.yaml"
SERVICES = DEPLOY / "payments-api-services.yaml"
COLORS = ("blue", "green")


class ReleaseError(Exception):
    pass


def other(color):
    return "green" if color == "blue" else "blue"


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load():
    state = json.loads(STATE.read_text())
    if state.get("live") not in COLORS:
        raise ReleaseError(f"release-state.json: live must be blue or green, got {state.get('live')!r}")
    return state


def images_block(state):
    repo = state["repository"].rstrip("/")
    v = state["versions"]
    sup = state["support_tags"]
    return (
        "# BEGIN images (written by scripts/gitops.py - do not edit by hand)\n"
        "images:\n"
        "  - name: payments-web\n"
        f"    newName: {repo}\n"
        f"    newTag: \"web-{v['web']}\"\n"
        "  - name: payments-api-blue\n"
        f"    newName: {repo}\n"
        f"    newTag: \"api-{v['blue']}\"\n"
        "  - name: payments-api-green\n"
        f"    newName: {repo}\n"
        f"    newTag: \"api-{v['green']}\"\n"
        "  - name: public.ecr.aws/docker/library/redis\n"
        f"    newName: {repo}\n"
        f"    newTag: \"{sup['redis']}\"\n"
        "  - name: public.ecr.aws/docker/library/busybox\n"
        f"    newName: {repo}\n"
        f"    newTag: \"{sup['busybox']}\"\n"
        "# END images\n"
    )


def services_yaml(state):
    live, idle = state["live"], other(state["live"])
    tags = state["versions"]
    return f"""# Written by scripts/gitops.py - do not edit by hand.
# payments-api         -> LIVE colour ({live}): what web and customers use
# payments-api-preview -> IDLE colour ({idle}): where a new version lands and is tested first
# Switching colour = changing one label in a selector. That is the whole promotion / rollback.
apiVersion: v1
kind: Service
metadata:
  name: payments-api
  labels: {{app: payments-api, kit: checkride}}
  annotations:
    release/color: "{live}"
    release/version: "{tags[live]}"
    release/previous-version: "{state.get('previous_live_version', '')}"
spec:
  selector: {{app: payments-api, color: {live}}}
  ports:
    - name: http
      port: 8080
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: payments-api-preview
  labels: {{app: payments-api, kit: checkride}}
  annotations:
    release/color: "{idle}"
    release/version: "{tags[idle]}"
spec:
  selector: {{app: payments-api, color: {idle}}}
  ports:
    - name: http
      port: 8080
      targetPort: 8080
"""


def save(state, action):
    history = state.setdefault("history", [])
    history.insert(0, {"at": now(), "action": action})
    del history[10:]
    STATE.write_text(json.dumps(state, indent=2) + "\n")
    text = KUSTOMIZATION.read_text()
    new_text, n = re.subn(r"# BEGIN images.*?# END images\n", images_block(state), text, flags=re.S)
    if n != 1:
        raise ReleaseError("k8s/kustomization.yaml: could not find the '# BEGIN images ... # END images' block")
    KUSTOMIZATION.write_text(new_text)
    SERVICES.write_text(services_yaml(state))


def describe(state):
    live, idle = state["live"], other(state["live"])
    t = state["versions"]
    return (f"LIVE colour: {live} ({t[live]})  |  IDLE colour: {idle} ({t[idle]})  |  web: {t['web']}  |  "
            f"previous live version: {state.get('previous_live_version') or '-'}")


def cmd_deploy(state, version):
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,100}", version):
        raise ReleaseError(f"not a valid version: {version!r}")
    v = state["versions"]
    if not state.get("initialized"):
        v["blue"] = v["green"] = v["web"] = version
        state["live"] = "blue"
        state["previous_live_version"] = ""
        state["initialized"] = True
        save(state, f"first release {version} on both colours, blue live")
        return f"First release: {version} on BOTH colours, blue is live. Argo CD will sync it and run the smoke-test gate."
    live, idle = state["live"], other(state["live"])
    if v[live] == version:
        raise ReleaseError(f"{version} is already LIVE on {live}; nothing to deploy")
    v[idle] = version
    v["web"] = version
    save(state, f"deploy {version} to idle colour {idle}")
    return (f"Deployed {version} to the IDLE colour ({idle}). Customers stay on {live} ({v[live]}). "
            f"Argo CD will sync it and run the smoke-test gate; promote only if it passes.")


def cmd_promote(state):
    live, idle = state["live"], other(state["live"])
    v = state["versions"]
    if not state.get("initialized"):
        raise ReleaseError("nothing has been released yet")
    if v[idle] == v[live]:
        raise ReleaseError(f"idle colour {idle} runs the same version as live ({v[live]}); nothing to promote")
    state["previous_live_version"] = v[live]
    state["live"] = idle
    save(state, f"promote {idle} ({v[idle]}) to live")
    return f"Customers now go to {idle} ({v[idle]}). {live} keeps {v[live]} for rollback."


def cmd_rollback(state):
    live, idle = state["live"], other(state["live"])
    v = state["versions"]
    prev = state.get("previous_live_version", "")
    if not prev:
        raise ReleaseError("no previous version recorded yet, so there is nothing to roll back to")
    if v[idle] != prev:
        raise ReleaseError(f"the idle colour {idle} now runs {v[idle]}, not the previous live version {prev} "
                           f"(a newer deploy replaced it). Fix forward: deploy a good version and promote it.")
    state["previous_live_version"] = v[live]
    state["live"] = idle
    save(state, f"rollback to {idle} ({prev})")
    return f"Rolled back: customers now go to {idle} ({prev}). {live} keeps {v[live]} for investigation."


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("show")
    d = sub.add_parser("deploy")
    d.add_argument("--version", required=True)
    sub.add_parser("promote")
    sub.add_parser("rollback")
    args = p.parse_args(argv)
    try:
        state = load()
        if args.cmd == "show":
            msg = describe(state)
        elif args.cmd == "deploy":
            msg = cmd_deploy(state, args.version)
        elif args.cmd == "promote":
            msg = cmd_promote(state)
        else:
            msg = cmd_rollback(state)
    except ReleaseError as err:
        print(f"REFUSED: {err}", file=sys.stderr)
        if os.environ.get("GITHUB_ACTIONS"):
            print(f"::error::{err}")
        return 1
    print(msg)
    if args.cmd != "show":
        print(describe(load()))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(f"### {args.cmd}\n\n{msg}\n\n`{describe(load())}`\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
