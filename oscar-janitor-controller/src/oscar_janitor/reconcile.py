"""
Reconcile a single namespace: run all checks, then either report (dry-run)
or act (enforce), depending on Config.mode.

This is the direct equivalent of `audit_namespace()` in oscar-janitor.sh --
same checks, same one-function-per-namespace shape -- except it's called
both periodically (via @kopf.timer) and reactively (via the stateless
@kopf.on.event handlers), instead of once per bash script invocation.
"""
from datetime import datetime, timezone

from kubernetes import client

from oscar_janitor.config import Config
from oscar_janitor.checks import (
    Finding,
    find_stale_jobs,
    find_bad_pods,
    find_orphan_configmaps_and_deploy_svc,
    find_pvc_issues,
    find_obsolete_knative_revisions,
    find_orphan_exposure,
    is_oscar_services_namespace,
)

_DELETE_BY_KIND = {
    "Job": lambda api, ns, name: api["batch"].delete_namespaced_job(
        name, ns, propagation_policy="Background"
    ),
    "Pod": lambda api, ns, name: api["core"].delete_namespaced_pod(name, ns),
    "ConfigMap": lambda api, ns, name: api["core"].delete_namespaced_config_map(name, ns),
    "Deployment": lambda api, ns, name: api["apps"].delete_namespaced_deployment(name, ns),
    "Service": lambda api, ns, name: api["core"].delete_namespaced_service(name, ns),
    "PersistentVolumeClaim": lambda api, ns, name: api["core"].delete_namespaced_persistent_volume_claim(
        name, ns
    ),
}

# apiVersion each Finding.kind needs for the Event's involvedObject reference.
_API_VERSION_BY_KIND = {
    "Job": "batch/v1",
    "Pod": "v1",
    "ConfigMap": "v1",
    "Deployment": "apps/v1",
    "Service": "v1",
    "PersistentVolumeClaim": "v1",
    "Ingress": "networking.k8s.io/v1",
    # Custom resources: Finding.api_version (taken from the object itself)
    # takes precedence; these are only fallbacks.
    "HTTPRoute": "gateway.networking.k8s.io/v1",
    "Middleware": "traefik.io/v1alpha1",
    "IngressRoute": "traefik.io/v1alpha1",
    "Revision": "serving.knative.dev/v1",
}


def _clients():
    return {
        "core": client.CoreV1Api(),
        "apps": client.AppsV1Api(),
        "batch": client.BatchV1Api(),
        "custom": client.CustomObjectsApi(),
        "net": client.NetworkingV1Api(),
    }


def _is_protected(labels: dict, cfg: Config) -> bool:
    return str(labels.get(cfg.protect_label_key, "")).lower() == "true"


def _emit_finding_event(core_v1: client.CoreV1Api, f: Finding, event_type: str, message: str, logger):
    """
    Create/update the Event directly in f.namespace, attached to the actual
    flagged resource (Job/Pod/ConfigMap/...), NOT to the Namespace object.

    Namespace is cluster-scoped (its own metadata.namespace is empty), so
    attaching an event to it via kopf.event() has nowhere real to land --
    in practice it ends up in the 'default' namespace instead of the
    services namespace you'd actually go look in. Attaching to the specific
    resource is both correct (a real namespace to create the Event in) and
    more useful: `kubectl describe job/<name> -n <ns>` shows the finding
    right on the object it's about.

    Uses a deterministic Event name (kind+name+reason) and patches it if it
    already exists, incrementing count/lastTimestamp -- the same
    coalescing behaviour client-go's EventRecorder gives you for free.
    Without this, a brand-new Event object gets created on every single
    reconcile pass (there can be many: the periodic timer plus every
    reactive handler), and since Kubernetes prunes Events after
    --event-ttl (1h by default), older findings silently disappear from
    `kubectl get events` even while the underlying resource is still there.
    """
    now = datetime.now(timezone.utc)
    event_name = f"oscar-janitor-{f.kind.lower()}-{f.name}-finding"[:253]
    involved = client.V1ObjectReference(
        api_version=f.api_version or _API_VERSION_BY_KIND.get(f.kind, "v1"),
        kind=f.kind,
        name=f.name,
        namespace=f.namespace,
    )
    try:
        existing = core_v1.read_namespaced_event(event_name, f.namespace)
        existing.count = (existing.count or 1) + 1
        existing.last_timestamp = now
        existing.message = message[:1024]
        existing.type = event_type
        existing.involved_object = involved
        core_v1.patch_namespaced_event(event_name, f.namespace, existing)
        return
    except client.exceptions.ApiException as exc:
        if exc.status not in (404, 403):
            logger.error(f"[{f.namespace}] failed to read/patch Event for {f.resource}: {exc}")
            return
        # 404 (doesn't exist yet) or 403 (e.g. missing 'get' RBAC on events):
        # fall through and just try to create it. Worst case on a 403 that
        # also blocks create, the create attempt below fails and is logged
        # -- but a 403 on read alone should never silently swallow the
        # finding when create might still work.

    event = client.CoreV1Event(
        metadata=client.V1ObjectMeta(name=event_name, namespace=f.namespace),
        involved_object=involved,
        reason="OscarJanitorFinding",
        message=message[:1024],  # Kubernetes caps Event message length
        type=event_type,
        first_timestamp=now,
        last_timestamp=now,
        count=1,
        source=client.V1EventSource(component="oscar-janitor-controller"),
    )
    try:
        core_v1.create_namespaced_event(f.namespace, event)
    except Exception as exc:  # noqa: BLE001 - never let event reporting break reconciliation
        logger.error(f"[{f.namespace}] failed to emit Event for {f.resource}: {exc}")


def reconcile_namespace(ns: str, cfg: Config, logger):
    api = _clients()

    if ns == cfg.manager_namespace:
        return

    try:
        ns_obj = api["core"].read_namespace(ns)
    except client.exceptions.ApiException as exc:
        if exc.status == 404:
            return  # namespace gone, nothing to reconcile
        raise
    if _is_protected(ns_obj.metadata.labels or {}, cfg):
        logger.debug(f"'{ns}' is protected ({cfg.protect_label_key}=true), skipping entirely")
        return

    if cfg.namespace_label_selector:
        # Namespace-level selector already filtered upstream by kopf's
        # `when=` predicate -- nothing extra to check here.
        pass
    elif not is_oscar_services_namespace(api["apps"], ns, cfg.discovery_label_key):
        logger.debug(f"'{ns}' does not look like an OSCAR services namespace, skipping")
        return

    stale_seconds = cfg.stale_job_days * 86400
    checks = [
        ("stale Jobs", lambda: find_stale_jobs(api["batch"], ns, stale_seconds)),
        ("Pods", lambda: find_bad_pods(api["core"], ns, cfg.crashloop_restart_threshold, stale_seconds)),
        ("ConfigMaps/Deployments/Services", lambda: find_orphan_configmaps_and_deploy_svc(
            api["core"], api["apps"], ns, cfg.discovery_label_key, custom=api["custom"])),
        ("PVCs", lambda: find_pvc_issues(
            api["core"], api["apps"], api["batch"], ns, stale_seconds, cfg.pvc_system_names)),
        ("Knative revisions", lambda: find_obsolete_knative_revisions(api["custom"], ns)),
        ("exposure resources", lambda: find_orphan_exposure(
            api["core"], api["net"], api["custom"], ns)),
    ]
    findings: list[Finding] = []
    for check_name, run_check in checks:
        # One failing check (e.g. a missing RBAC verb) must not blind the
        # others, but the failure is logged loudly instead of swallowed.
        try:
            findings += run_check()
        except Exception as exc:  # noqa: BLE001
            logger.error(f"[{ns}] check '{check_name}' failed: {exc}")

    if not findings:
        logger.debug(f"[{ns}] no findings")
        return

    logger.info(f"[{ns}] {len(findings)} finding(s), mode={cfg.mode}")

    for f in findings:
        if _is_protected(f.labels, cfg):
            logger.debug(f"[{ns}] {f.resource} is protected ({cfg.protect_label_key}=true), skipping")
            continue

        message = f"{f.category}: {f.resource} -- {f.detail}"
        will_delete = cfg.mode == "enforce" and f.kind in cfg.enforce_allowed_kinds and f.deletable

        logger.warning(f"[{ns}] {message}")
        _emit_finding_event(
            api["core"], f,
            event_type="Normal" if will_delete else "Warning",
            message=message,
            logger=logger,
        )

        if cfg.mode != "enforce":
            continue
        if f.kind not in cfg.enforce_allowed_kinds:
            logger.debug(
                f"[{ns}] {f.resource}: kind='{f.kind}' not in enforce_allowed_kinds "
                f"({','.join(cfg.enforce_allowed_kinds)}), reporting only"
            )
            continue

        if not f.deletable:
            logger.debug(f"[{ns}] {f.resource}: finding is marked non-deletable, reporting only")
            continue

        delete_fn = _DELETE_BY_KIND.get(f.kind)
        if delete_fn is None:
            logger.warning(f"[{ns}] no delete handler for kind={f.kind}, skipping")
            continue
        try:
            delete_fn(api, f.namespace, f.name)
            logger.info(f"[{ns}] deleted {f.resource}")
        except Exception as exc:  # noqa: BLE001 - log and keep reconciling the rest
            logger.error(f"[{ns}] failed to delete {f.resource}: {exc}")
