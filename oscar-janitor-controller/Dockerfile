FROM python:3.12-slim

# Non-root user the Deployment's securityContext will run as.
RUN groupadd --gid 10001 janitor && \
    useradd --uid 10001 --gid janitor --no-create-home --shell /usr/sbin/nologin janitor

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY src/ ./src/
COPY entrypoint.sh ./entrypoint.sh
ENV PYTHONPATH=/app/src

# chmod here, so the image works even if the checkout lost the executable bit.
RUN chmod 0755 /app/entrypoint.sh && chown -R janitor:janitor /app
USER 10001:10001

# entrypoint.sh runs kopf as a foreground long-lived process (exec, so kopf is
# PID 1 and handles SIGTERM gracefully) with:
#   --liveness   health endpoint for the Deployment's probes
#   --peering    leader election across replicas (see deploy/kopf-peering.yaml)
#   --priority   a DIFFERENT value per replica (start time in ms); with equal
#                priorities kopf pauses every replica, including itself.
ENTRYPOINT ["/app/entrypoint.sh"]
