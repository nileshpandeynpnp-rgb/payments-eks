"""Tests for scripts/gitops.py: first release, deploy -> promote -> rollback, and the safety refusals."""
import importlib.util
import json
import shutil
from pathlib import Path

import pytest
import yaml

HERE = Path(__file__).resolve().parents[1]
REPO = "123456789012.dkr.ecr.ap-south-1.amazonaws.com/checkride/test"


@pytest.fixture
def g(tmp_path, monkeypatch):
    spec = importlib.util.spec_from_file_location("gitops_under_test", HERE / "gitops.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    k8s = tmp_path / "k8s"
    shutil.copytree(HERE.parent / "k8s", k8s)
    state = json.loads((k8s / "release-state.json").read_text())
    state.update(repository=REPO, initialized=False, live="blue", previous_live_version="", history=[],
                 versions={"blue": "x", "green": "x", "web": "x"})
    (k8s / "release-state.json").write_text(json.dumps(state))
    monkeypatch.setattr(mod, "DEPLOY", k8s)
    monkeypatch.setattr(mod, "STATE", k8s / "release-state.json")
    monkeypatch.setattr(mod, "KUSTOMIZATION", k8s / "kustomization.yaml")
    monkeypatch.setattr(mod, "SERVICES", k8s / "payments-api-services.yaml")
    return mod


def images(g):
    return {i["name"]: (i["newName"], i["newTag"]) for i in yaml.safe_load(g.KUSTOMIZATION.read_text())["images"]}


def live_color(g):
    live = list(yaml.safe_load_all(g.SERVICES.read_text()))[0]
    assert live["metadata"]["name"] == "payments-api"
    return live["spec"]["selector"]["color"]


def test_first_release_goes_to_both_colours(g):
    assert g.main(["deploy", "--version", "1.0.0-aaaaaaa"]) == 0
    img = images(g)
    assert img["payments-api-blue"] == (REPO, "api-1.0.0-aaaaaaa")
    assert img["payments-api-green"] == (REPO, "api-1.0.0-aaaaaaa")
    assert img["payments-web"] == (REPO, "web-1.0.0-aaaaaaa")
    assert img["public.ecr.aws/docker/library/redis"] == (REPO, "redis-7.4-alpine")
    assert live_color(g) == "blue"


def test_second_release_goes_to_idle_only(g):
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    assert g.main(["deploy", "--version", "1.1.0-bbbbbbb"]) == 0
    img = images(g)
    assert img["payments-api-blue"][1] == "api-1.0.0-aaaaaaa"     # live, untouched
    assert img["payments-api-green"][1] == "api-1.1.0-bbbbbbb"    # idle, new version
    assert live_color(g) == "blue"


def test_promote_then_rollback(g):
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    g.main(["deploy", "--version", "1.1.0-bbbbbbb"])
    assert g.main(["promote"]) == 0
    assert live_color(g) == "green"
    assert g.load()["previous_live_version"] == "1.0.0-aaaaaaa"
    assert g.main(["rollback"]) == 0
    assert live_color(g) == "blue"


def test_rollback_refused_when_previous_version_overwritten(g):
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    g.main(["deploy", "--version", "1.1.0-bbbbbbb"])
    g.main(["promote"])                                  # green live 1.1.0, blue keeps 1.0.0
    g.main(["deploy", "--version", "1.2.0-ccccccc"])     # overwrites blue (idle) with a new build
    assert g.main(["rollback"]) == 1
    assert live_color(g) == "green"


def test_promote_refused_when_nothing_new(g):
    assert g.main(["promote"]) == 1                      # nothing released
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    assert g.main(["promote"]) == 1                      # both colours identical


def test_deploy_refuses_live_version_and_bad_version(g):
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    assert g.main(["deploy", "--version", "1.0.0-aaaaaaa"]) == 1
    assert g.main(["deploy", "--version", "bad version!"]) == 1


def test_services_file_has_live_and_preview(g):
    g.main(["deploy", "--version", "1.0.0-aaaaaaa"])
    docs = list(yaml.safe_load_all(g.SERVICES.read_text()))
    assert [d["metadata"]["name"] for d in docs] == ["payments-api", "payments-api-preview"]
    assert docs[1]["spec"]["selector"]["color"] == "green"
