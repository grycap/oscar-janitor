FROM python:3.12-slim

# Non-root user the Deployment's securityContext will run as.
RUN groupadd --gid 10001 janitor && \
    useradd --uid 10001 --gid janitor --no-create-home --shell /usr/sbin/nologin janitor

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY src/ ./src/
ENV PYTHONPATH=/app/src

RUN chown -R janitor:janitor /app
USER 10001:10001

# kopf handles SIGTERM gracefully; runs as a foreground long-lived process.
# --liveness exposes a health endpoint for the Deployment's livenessProbe.
# --peering enables leader election across replicas (see deploy/kopf-peering.yaml).
ENTRYPOINT ["kopf", "run", "-m", "oscar_janitor.handlers", "--all-namespaces", \
            "--liveness=http://0.0.0.0:8080/healthz", \
            "--peering=oscar-janitor"]
