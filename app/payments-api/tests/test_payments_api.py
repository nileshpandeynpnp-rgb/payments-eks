"""Unit tests for payments-api. They use a fake Redis, so they run anywhere (laptop or CI)."""
import importlib.util
from pathlib import Path

import fakeredis
import pytest

# Load ../app.py under a unique name, so both apps' tests can run in one pytest call.
_spec = importlib.util.spec_from_file_location("payments_api_app", Path(__file__).resolve().parents[1] / "app.py")
_module = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_module)
create_app = _module.create_app


@pytest.fixture
def client():
    app = create_app(redis_client=fakeredis.FakeRedis(decode_responses=True), defect="none", version="test-1")
    return app.test_client()


def test_live(client):
    assert client.get("/health/live").status_code == 200


def test_ready_when_redis_up(client):
    r = client.get("/health/ready")
    assert r.status_code == 200
    assert r.get_json()["status"] == "ready"


def test_pay_approves_and_stores(client):
    r = client.post("/pay", data={"amount": "250"})
    body = r.get_json()
    assert r.status_code == 200
    assert body["status"] == "approved"
    assert body["amount"] == 250.0
    assert body["version"] == "test-1"
    recent = client.get("/payments/recent").get_json()
    assert recent["total"] == 1
    assert recent["recent"][0]["payment_id"] == body["payment_id"]


def test_pay_accepts_json(client):
    r = client.post("/pay", json={"amount": 99.5})
    assert r.status_code == 200


@pytest.mark.parametrize("amount", ["", "abc", "0", "-5"])
def test_pay_rejects_bad_amount(client, amount):
    r = client.post("/pay", data={"amount": amount})
    assert r.status_code == 400
    assert r.get_json()["status"] == "rejected"


def test_recent_keeps_last_ten(client):
    for i in range(15):
        client.post("/pay", data={"amount": str(i + 1)})
    recent = client.get("/payments/recent").get_json()
    assert recent["total"] == 15
    assert len(recent["recent"]) == 10
