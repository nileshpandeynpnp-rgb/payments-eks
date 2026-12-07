"""Unit tests for web. payments-api is replaced by a fake, so no network is needed."""
import importlib.util
from pathlib import Path

import pytest
import requests

# Load ../app.py under a unique name, so both apps' tests can run in one pytest call.
_spec = importlib.util.spec_from_file_location("web_app", Path(__file__).resolve().parents[1] / "app.py")
_module = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_module)
create_app = _module.create_app


class FakeResponse:
    def __init__(self, status, body):
        self.status_code = status
        self._body = body

    def json(self):
        if self._body is None:
            raise ValueError("not json")
        return self._body


class FakeHttp:
    def __init__(self, response=None, error=None):
        self.response, self.error, self.calls = response, error, []

    def request(self, method, url, **kwargs):
        self.calls.append((method, url, kwargs))
        if self.error:
            raise self.error
        return self.response


def make(http):
    return create_app(payments_url="http://payments-api:8080", version="web-test", http=http).test_client()


def test_page_shows_version():
    r = make(FakeHttp()).get("/")
    assert r.status_code == 200
    assert b"web-test" in r.data


def test_pay_forwards_to_service_name():
    http = FakeHttp(FakeResponse(200, {"status": "approved", "version": "api-1"}))
    r = make(http).post("/api/pay", data={"amount": "100"})
    assert r.status_code == 200
    assert r.get_json()["status"] == "approved"
    assert r.get_json()["web_version"] == "web-test"
    method, url, kwargs = http.calls[0]
    assert (method, url) == ("POST", "http://payments-api:8080/pay")
    assert kwargs["json"] == {"amount": "100"}


def test_pay_passes_api_errors_through():
    http = FakeHttp(FakeResponse(500, {"status": "error", "reason": "payment gateway error"}))
    r = make(http).post("/api/pay", json={"amount": 5})
    assert r.status_code == 500


def test_api_down_gives_502_not_crash():
    r = make(FakeHttp(error=requests.ConnectionError())).post("/api/pay", json={"amount": 5})
    assert r.status_code == 502
    assert "unreachable" in r.get_json()["reason"]


@pytest.mark.parametrize("path", ["/health/live", "/health/ready"])
def test_health(path):
    assert make(FakeHttp()).get(path).status_code == 200
