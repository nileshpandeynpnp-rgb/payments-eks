"""web: the customer-facing page. It never touches Redis itself; it calls payments-api
through the Kubernetes Service name (http://payments-api:8080), which is the
"service communication" part of the demo.

Endpoints
  GET  /                 small payment page
  POST /api/pay          forwards a payment to payments-api and returns its answer
  GET  /api/recent       forwards to payments-api /payments/recent
  GET  /health/live      liveness
  GET  /health/ready     readiness (does NOT depend on payments-api, so the page
                         stays up and shows a clear error if the API is down)

Behind the shared ALB the app is reached on its own path, e.g. /nilesh-p/ (env BASE_PATH).
Every route also works under that prefix, and the page calls the API under the same prefix.
"""
import os
import socket

import requests
from flask import Blueprint, Flask, jsonify, request

PAGE = """<!doctype html>
<html><head><meta charset="utf-8"><title>Payments demo</title>
<style>
 body{font-family:system-ui,sans-serif;max-width:640px;margin:40px auto;padding:0 16px;color:#1a1a1a}
 h1{font-size:22px} .box{border:1px solid #ddd;border-radius:8px;padding:16px;margin:16px 0}
 button{padding:8px 16px;font-size:15px} input{padding:6px;font-size:15px;width:120px}
 .ok{color:#0a7a2f} .bad{color:#b3261e} table{width:100%;border-collapse:collapse;font-size:14px}
 td,th{border-bottom:1px solid #eee;padding:4px;text-align:left}
</style></head>
<body>
<h1>Payments demo</h1>
<p>web version <b>{web_version}</b> on Pod <code>{pod}</code></p>
<div class="box">
  Amount: <input id="amount" value="100"> <button onclick="pay()">Pay</button>
  <p id="result"></p>
</div>
<div class="box"><b>Recent payments</b> (<span id="total">0</span> in total)
  <table><thead><tr><th>Time</th><th>ID</th><th>Amount</th><th>API version</th><th>API Pod</th></tr></thead>
  <tbody id="rows"></tbody></table>
</div>
<script>
const BASE = '{base}';
async function pay(){
  const r = await fetch(BASE + '/api/pay',{method:'POST',headers:{'Content-Type':'application/json'},
                         body:JSON.stringify({amount:document.getElementById('amount').value})});
  const b = await r.json();
  const el = document.getElementById('result');
  el.className = r.ok ? 'ok' : 'bad';
  el.textContent = r.ok ? `Approved ${b.payment_id} by payments-api ${b.version}`
                        : `Failed (${r.status}): ${b.reason || 'unknown error'}`;
  load();
}
async function load(){
  const r = await fetch(BASE + '/api/recent'); if(!r.ok) return;
  const b = await r.json();
  document.getElementById('total').textContent = b.total;
  document.getElementById('rows').innerHTML = b.recent.map(p =>
    `<tr><td>${p.at}</td><td>${p.payment_id}</td><td>${p.amount}</td><td>${p.version}</td><td>${p.pod}</td></tr>`).join('');
}
load(); setInterval(load, 3000);
</script>
</body></html>"""


def create_app(payments_url=None, version=None, http=None, base_path=None):
    app = Flask(__name__)
    site = Blueprint("site", __name__)
    payments_url = (payments_url or os.environ.get("PAYMENTS_URL", "http://payments-api:8080")).rstrip("/")
    base = (base_path if base_path is not None else os.environ.get("BASE_PATH", "")).strip().rstrip("/")
    if base and not base.startswith("/"):
        base = "/" + base
    version = version or os.environ.get("APP_VERSION", "dev")
    pod = socket.gethostname()
    http = http or requests.Session()

    def forward(method, path, **kwargs):
        try:
            # "Connection: close" = a fresh connection per call, so after a blue-green
            # switch the very next payment already goes to the new colour.
            r = http.request(method, f"{payments_url}{path}", timeout=5,
                             headers={"Connection": "close"}, **kwargs)
        except requests.RequestException as err:
            return jsonify(status="error", reason=f"payments-api unreachable: {err.__class__.__name__}",
                           web_version=version), 502
        try:
            body = r.json()
        except ValueError:
            body = {"status": "error", "reason": f"payments-api returned non-JSON (HTTP {r.status_code})"}
        body["web_version"] = version
        return jsonify(body), r.status_code

    @site.get("/")
    def index():
        prefix = base if base and request.path.startswith(base + "/") else ""
        return PAGE.replace("{web_version}", version).replace("{pod}", pod).replace("{base}", prefix)

    @site.post("/api/pay")
    def pay():
        data = request.get_json(silent=True) or request.form
        return forward("POST", "/pay", json={"amount": data.get("amount")})

    @site.get("/api/recent")
    def recent():
        return forward("GET", "/payments/recent")

    @site.get("/health/live")
    def live():
        return jsonify(status="alive", version=version)

    @site.get("/health/ready")
    def ready():
        return jsonify(status="ready", version=version)

    app.register_blueprint(site)                                   # /, /api/..., /health/...
    if base:
        app.register_blueprint(site, url_prefix=base, name="site_prefixed")  # /nilesh-p/...
    return app


if __name__ == "__main__":
    create_app().run(host="0.0.0.0", port=8080)
