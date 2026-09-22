"""
kopf entrypoint. Run with:

    kopf run -m oscar_janitor.handlers --all-namespaces

Design (the hybrid discussed in the README): a periodic per-namespace
resync (@kopf.timer on Namespace objects) is the safety net that catches
garbage which doesn't originate from a delete event (e.g. a Job aging past
its TTL). On top of that, a handful of @kopf.on.delete / @kopf.on.field
handlers react immediately to the events that most commonly leave garbage
behind, so cleanup doesn't have to wait for the next resync tick.
"""
import kopf

from oscar_janitor.config import load_config
from oscar_janitor.reconcile import reconcile_namespace

CFG = load_config()


def _namespace_matches(name, labels, **_) -> bool:
    if name == CFG.manager_namespace:
        return False
    if CFG.namespace_label_selector:
        key, _, value = CFG.namespace_label_selector.partition("=")
        labels = labels or {}
        return labels.get(key) == value if value else key in labels
    return True  # further filtered inside reconcile_namespace() by Deployment label


# ---------------------------------------------------------------------------
# Periodic resync -- one timer per Namespace object, every resync_interval_seconds.
# Equivalent to running oscar-janitor.sh --all-user-namespaces on a cron.
# ---------------------------------------------------------------------------
@kopf.timer("", "v1", "namespaces", interval=CFG.resync_interval_seconds, when=_namespace_matches)
def periodic_resync(name, logger, **_):
    reconcile_namespace(name, CFG, logger)


# ---------------------------------------------------------------------------
# Event-driven fast path: react immediately to the deletions that most
# commonly leave orphaned resources behind.
# ---------------------------------------------------------------------------
@kopf.on.delete("apps", "v1", "deployments")
def on_deployment_deleted(namespace, name, logger, **_):
    logger.info(f"Deployment '{name}' deleted in '{namespace}', triggering reconcile")
    reconcile_namespace(namespace, CFG, logger)


@kopf.on.delete("", "v1", "configmaps")
def on_configmap_deleted(namespace, name, logger, **_):
    if name in ("kube-root-ca.crt",):
        return
    logger.info(f"ConfigMap '{name}' deleted in '{namespace}', triggering reconcile")
    reconcile_namespace(namespace, CFG, logger)


@kopf.on.field("batch", "v1", "jobs", field="status.conditions")
def on_job_terminal(namespace, name, logger, **_):
    # Fires whenever a Job's conditions change, in particular when it
    # transitions into Complete/Failed -- lets a very short-TTL setup react
    # right after a Job finishes instead of waiting for the next resync.
    logger.debug(f"Job '{name}' conditions changed in '{namespace}', triggering reconcile")
    reconcile_namespace(namespace, CFG, logger)
