# payments-api image. Small Python base from Amazon's public registry (no Docker Hub limits).
FROM public.ecr.aws/docker/library/python:3.12-slim

# The pipeline passes the version (e.g. 1.0.0-a1b2c3d) so every Pod can say which build it runs.
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION} \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py defect.txt ./

# Run as a normal user, never as root.
RUN useradd --uid 10001 --no-create-home appuser
USER 10001

EXPOSE 8080
CMD ["gunicorn", "--bind", "0.0.0.0:8080", "--workers", "2", "--no-control-socket", "--timeout", "30", "--access-logfile", "-", "app:create_app()"]
