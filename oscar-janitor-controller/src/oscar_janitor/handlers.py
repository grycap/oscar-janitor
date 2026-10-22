"""
kopf entrypoint. Run with:

    kopf run -m oscar_janitor.handlers --all-namespaces

Design (the hybrid discussed in the README): a periodic per-namespace
resync (@kopf.timer on Namespace objects) is the safety net that catches
garbage which doesn't originate from a delete event (e.g. a Job aging past
its TTL). On top of that, a few reactive handlers trigger an immediate
reconcile of the affected namespace on the events that most commonly leave
garbage behind.

The reactive handlers are @kopf.on.event (stateless), NOT @kopf.on.delete /
@kopf.on.field. Those two are persistent: kopf adds a finalizer (on.delete)
or writes progress annotations to every object it watches. Watching every
Deployment and ConfigMap of the cluster that way means that, if the
controller is down, those objects cannot be deleted (finalizer), and the
handler would run while the object is still Terminating, before the orphan
it leaves behind is visible. on.event fires on the raw watch event, after
the fact, and writes nothing to the objects.
"""
import threading
import time

import kopf

from oscar_janitor.config import load_config
from oscar_janitor.reconcile import reconcile_namespace

CFG = load_config()

_last_reconcile: dict = {}
_lock = threading.Lock()


def _namespace_matches(name, labels, **_) -> bool:
    if name == CFG.manager_namespace:
        return False
    if CFG.namespace_label_selector:
        key, _, value = CFG.namespace_label_selector.partition("=")
        labels = labels or {}
        return labels.get(key) == value if value else key in labels
    return True  # further filtered inside reconcile_namespace() by Deployment label


def _debounced(ns: str) -> bool:
    """
    True if a reconcile of `ns` may run now. Leading-edge debounce: the first
    event runs immediately, further events within event_debounce_seconds are
    skipped (the periodic resync covers anything missed).
    """
    now = time.monotonic()
    with _lock:
        if now - _last_reconcile.get(ns, float("-inf")) < CFG.event_debounce_seconds:
            return False
        _last_reconcile[ns] = now
        return True


def _react(namespace, logger, why: str):
    if not namespace:
        return
    if not _debounced(namespace):
        logger.debug(f"{why}; reconcile of '{namespace}' skipped (debounce)")
        return
    logger.info(f"{why}, triggering reconcile")
    reconcile_namespace(namespace, CFG, logger)


def _job_is_terminal(job: dict) -> bool:
    conditions = (job.get("status") or {}).get("conditions") or []
    return any(
        c.get("type") in ("Complete", "Failed") and c.get("status") == "True"
        for c in conditions
    )


# `when=` filters run BEFORE kopf invokes (and logs) a handler. Without them,
# every watch event of every Deployment, ConfigMap and Job of the cluster would
# invoke its handler and log "Handler '...' is invoked/succeeded" just to be
# ignored. kopf passes the same kwargs as to the handler (event, name, ...).
def _deployment_deleted(event, **_) -> bool:
    return event.get("type") == "DELETED"


def _configmap_deleted(event, name, **_) -> bool:
    return event.get("type") == "DELETED" and name != "kube-root-ca.crt"


def _job_became_terminal(event, **_) -> bool:
    return event.get("type") in ("ADDED", "MODIFIED") and _job_is_terminal(event.get("object") or {})


# ---------------------------------------------------------------------------
# Periodic resync -- one timer per Namespace object, every resync_interval_seconds.
# Equivalent to running oscar-janitor.sh --all-user-namespaces on a cron.
# ---------------------------------------------------------------------------
@kopf.timer("", "v1", "namespaces", interval=CFG.resync_interval_seconds, when=_namespace_matches)
def periodic_resync(name, logger, **_):
    reconcile_namespace(name, CFG, logger)


# ---------------------------------------------------------------------------
# Event-driven fast path (stateless: no finalizers, nothing written to the objects).
# Creation of ConfigMaps/Deployments/PVCs deliberately has no trigger: a
# freshly created resource may complete correctly a moment later.
# ---------------------------------------------------------------------------
@kopf.on.event("apps", "v1", "deployments", when=_deployment_deleted)
def on_deployment_event(event, namespace, name, logger, **_):
    _react(namespace, logger, f"Deployment '{name}' deleted in '{namespace}'")


@kopf.on.event("", "v1", "configmaps", when=_configmap_deleted)
def on_configmap_event(event, namespace, name, logger, **_):
    _react(namespace, logger, f"ConfigMap '{name}' deleted in '{namespace}'")


@kopf.on.event("batch", "v1", "jobs", when=_job_became_terminal)
def on_job_event(event, namespace, name, logger, **_):
    # Reacts when a Job is (seen) in a terminal condition. Only useful with a
    # very short stale threshold: a Job that just finished is not stale yet.
    _react(namespace, logger, f"Job '{name}' is terminal in '{namespace}'")