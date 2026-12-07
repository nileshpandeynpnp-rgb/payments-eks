"""payments-api: takes a payment, stores it in Redis, and says which version answered.

Endpoints
  POST /pay              take a payment (form field or JSON "amount")
  GET  /payments/recent  last 10 payments
  GET  /version          version and Pod name
  GET  /health/live      liveness: is the process alive?
  GET  /health/ready     readiness: can it reach Redis, so can it take payments?
"""
import json
import os
import socket
import time
import uuid
from pathlib import Path

import redis
from flask import Flask, jsonify, request

HERE = Path(__file__).parent


def read_defect():
    """Demo switch. 'none' = healthy. 'payments-fail' = every payment fails with 500.
    'crash' = the process exits at start-up. 'slow' = every payment takes 3 seconds."""
    f = HERE / "defect.txt"
    return f.read_text().strip() if f.exists() else "none"


def create_app(redis_client=None, defect=None, version=None):
    app = Flask(__name__)
    defect = defect if defect is not None else read_defect()
    version = version or os.environ.get("APP_VERSION", "dev")
    pod = socket.gethostname()

    if defect == "crash":
        print("defect=crash: refusing to start", flush=True)
        raise SystemExit(3)  # 3 tells gunicorn "worker failed to boot", so the whole container exits

    if redis_client is None:
        redis_client = redis.Redis(
            host=os.environ.get("REDIS_HOST", "redis"),
            port=int(os.environ.get("REDIS_PORT", "6379")),
            socket_connect_timeout=2,
            socket_timeout=2,
            decode_responses=True,
        )

    @app.get("/health/live")
    def live():
        return jsonify(status="alive", version=version)

    @app.get("/health/ready")
    def ready():
        try:
            redis_client.ping()
        except redis.RedisError as err:
            return jsonify(status="not-ready", reason=f"redis: {err}"), 503
        return jsonify(status="ready", version=version)

    @app.get("/version")
    def show_version():
        return jsonify(version=version, pod=pod, defect=defect)

    @app.post("/pay")
    def pay():
        data = request.get_json(silent=True) or request.form
        try:
            amount = float(data.get("amount", ""))
        except (TypeError, ValueError):
            return jsonify(status="rejected", reason="amount must be a number", version=version), 400
        if amount <= 0:
            return jsonify(status="rejected", reason="amount must be above 0", version=version), 400

        if defect == "slow":
            time.sleep(3)
        if defect == "payments-fail":
            return jsonify(status="error", reason="payment gateway error", version=version, pod=pod), 500

        payment = {
            "payment_id": uuid.uuid4().hex[:12],
            "amount": round(amount, 2),
            "status": "approved",
            "version": version,
            "pod": pod,
            "at": time.strftime("%H:%M:%S"),
        }
        try:
            pipe = redis_client.pipeline()
            pipe.incr("payments:count")
            pipe.lpush("payments:recent", json.dumps(payment))
            pipe.ltrim("payments:recent", 0, 9)
            pipe.execute()
        except redis.RedisError as err:
            return jsonify(status="error", reason=f"could not save payment: {err}", version=version, pod=pod), 503
        return jsonify(payment)

    @app.get("/payments/recent")
    def recent():
        try:
            items = [json.loads(x) for x in redis_client.lrange("payments:recent", 0, 9)]
            count = int(redis_client.get("payments:count") or 0)
        except redis.RedisError as err:
            return jsonify(status="error", reason=f"redis: {err}"), 503
        return jsonify(total=count, recent=items)

    return app


if __name__ == "__main__":
    create_app().run(host="0.0.0.0", port=8080)
