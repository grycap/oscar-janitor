"""
Detection heuristics ported 1:1 from oscar-janitor.sh.

Each function is a pure(ish) read-only check: it takes Kubernetes API
clients plus a namespace, and returns a list of Finding objects. Nothing in
this module deletes anything -- that decision belongs to reconcile.py, based
on Config.mode.
"""
from dataclasses import dataclass, field
from datetime import datetime, timezone

from kubernetes import client
from kubernetes.client.rest import ApiException


@dataclass
class Finding:
    category: str
    namespace: str
    resource: str        # e.g. "job/my-job", "pvc/my-pvc"
    detail: str
    kind: str             # "Job", "Pod", "ConfigMap", "Deployment", "Service", "PersistentVolumeClaim"
    name: str
    labels: dict = field(default_factory=dict)  # the resource's own labels, for protect-label checks
    # False for findings that must NEVER be auto-deleted, even in enforce mode
    # and even if the kind is allow-listed (e.g. a Deployment of a live
    # Knative service: deleting it would break an active OSCAR service).
    deletable: bool = True
    # apiVersion for the Event's involvedObject when it cannot be derived from
    # `kind` alone (custom resources whose group varies, e.g. Traefik).
    api_version: str | None = None


def _now():
    return datetime.now(timezone.utc)


# ---------------------------------------------------------------------------
# 1. Stale invocation Jobs
# ---------------------------------------------------------------------------
def find_stale_jobs(batch_v1: client.BatchV1Api, ns: str, stale_seconds: int):
    """
    Only flag Jobs that
      1. reached a terminal condition (Complete or Failed in status.conditions),
      2. have a real finish time,
      3. finished more than stale_seconds ago,
      4. do NOT already carry their own ttlSecondsAfterFinished (Kubernetes
         will garbage-collect those on its own).

    Finish time: Kubernetes only sets status.completionTime when a Job
    SUCCEEDS. For a Failed Job it is never set, so requiring it would mean
    failed Jobs are never reported and pile up forever; for those, the
    lastTransitionTime of the Failed condition is used instead.
    Active and Kueue-suspended (spec.suspend=True) Jobs have neither
    conditions nor a finish time and are correctly ignored.
    """
    findings = []
    jobs = batch_v1.list_namespaced_job(ns).items
    for job in jobs:
        if job.spec.ttl_seconds_after_finished is not None:
            continue  # protected by its own retention policy

        conditions = job.status.conditions or []
        is_complete = any(c.type == "Complete" and c.status == "True" for c in conditions)
        is_failed = any(c.type == "Failed" and c.status == "True" for c in conditions)
        # Defensive fallback for older clusters without populated conditions.
        is_complete = is_complete or (job.status.succeeded or 0) > 0

        if not (is_complete or is_failed):
            continue  # active or suspended, not terminal -> not a candidate

        finished_at = job.status.completion_time
        if finished_at is None and is_failed:
            finished_at = next(
                (c.last_transition_time for c in conditions
                 if c.type == "Failed" and c.status == "True" and c.last_transition_time),
                None,
            )
        if finished_at is None:
            continue

        age = (_now() - finished_at).total_seconds()
        if age <= stale_seconds:
            continue

        status_label = "Complete" if is_complete else "Failed"
        verb = "Completed" if is_complete else "Failed"
        findings.append(Finding(
            category=f"Final invocation job ({status_label})",
            namespace=ns,
            resource=f"job/{job.metadata.name}",
            detail=(
                f"{verb} {int(age // 86400)} days ago ({finished_at.isoformat()}) -- "
                "consider setting ttlSecondsAfterFinished in the OSCAR worker to automate this"
            ),
            kind="Job",
            name=job.metadata.name,
            labels=job.metadata.labels or {},
        ))
    return findings


# ---------------------------------------------------------------------------
# 2. Residual / unhealthy Pods
# ---------------------------------------------------------------------------
def _pod_finished_at(pod):
    """
    When did this Pod stop? Latest container finishedAt (init containers
    included); if none (e.g. Evicted Pods), status.startTime, then
    metadata.creationTimestamp. None if no timestamp is available.
    """
    statuses = list(pod.status.container_statuses or []) + list(pod.status.init_container_statuses or [])
    finished = [
        cs.state.terminated.finished_at
        for cs in statuses
        if cs.state and cs.state.terminated and cs.state.terminated.finished_at
    ]
    if finished:
        return max(finished)
    return pod.status.start_time or pod.metadata.creation_timestamp


def find_bad_pods(core_v1: client.CoreV1Api, ns: str, crashloop_threshold: int, stale_seconds: int):
    """
    Terminated Pods (Succeeded/Failed/Evicted) are only reported once they
    are older than stale_seconds -- the same threshold used for Jobs.
    Otherwise every Pod would be flagged the moment its Job finishes, and
    deleting it in enforce mode would throw away the logs of a recent
    invocation. If its age cannot be determined, the Pod is NOT reported
    (when in doubt, don't flag). CrashLoopBackOff Pods are Running, so they
    are judged by restart count, not by age.
    """
    findings = []
    pods = core_v1.list_namespaced_pod(ns).items
    for pod in pods:
        phase = pod.status.phase
        reason = pod.status.reason or ""

        if phase in ("Failed", "Succeeded") or reason == "Evicted":
            finished_at = _pod_finished_at(pod)
            if finished_at is None:
                continue
            age = (_now() - finished_at).total_seconds()
            if age <= stale_seconds:
                continue
            findings.append(Finding(
                category=f"Residual invocation Pod ({phase}{'/' + reason if reason else ''})",
                namespace=ns,
                resource=f"pod/{pod.metadata.name}",
                detail=f"Terminated {int(age // 86400)} days ago -- Terminated Pod from an OSCAR execution that still exists",
                kind="Pod",
                name=pod.metadata.name,
                labels=pod.metadata.labels or {},
            ))
            continue

        restarts = sum((cs.restart_count or 0) for cs in (pod.status.container_statuses or []))
        waiting_reasons = [
            cs.state.waiting.reason
            for cs in (pod.status.container_statuses or [])
            if cs.state and cs.state.waiting
        ]
        if "CrashLoopBackOff" in waiting_reasons and restarts >= crashloop_threshold:
            findings.append(Finding(
                category="Pod stuck in CrashLoopBackOff",
                namespace=ns,
                resource=f"pod/{pod.metadata.name}",
                detail=f"restartCount={restarts} -- check logs before deciding whether to fix or remove it",
                kind="Pod",
                name=pod.metadata.name,
                labels=pod.metadata.labels or {},
            ))
    return findings


# ---------------------------------------------------------------------------
# 3 & 4. Orphaned ConfigMaps / Deployments / Services
# ---------------------------------------------------------------------------
def _list_ksvc_names(custom, ns: str):
    """
    Names of the Knative Services (ksvc) in `ns`, or None when they cannot be
    listed (no client given, or the Knative CRD is not installed -> 404).
    Other API errors (e.g. 403 from missing RBAC) are NOT swallowed: silently
    falling back to the name heuristic would reintroduce false positives.
    """
    if custom is None:
        return None
    try:
        items = custom.list_namespaced_custom_object(
            "serving.knative.dev", "v1", ns, "services"
        ).get("items", [])
    except ApiException as exc:
        if exc.status == 404:
            return None
        raise
    return {i["metadata"]["name"] for i in items}


def find_orphan_configmaps_and_deploy_svc(
    core_v1: client.CoreV1Api,
    apps_v1: client.AppsV1Api,
    ns: str,
    discovery_label_key: str = "serving.knative.dev/service",
    custom: client.CustomObjectsApi | None = None,
):
    """
    Matches ConfigMap/Deployment/Service by the OSCAR service's *base name*,
    not by exact resource name. Knative appends revision suffixes to the
    resources it creates (a service "eramon-hub-imagick" gets a Deployment
    named "eramon-hub-imagick-00001-deployment", a Service
    "eramon-hub-imagick-00001-private", etc.), so comparing resource names
    literally makes every healthy service look orphaned. Knative labels all
    of these with `serving.knative.dev/service=<base-name>`, which is used
    here (and for namespace discovery) as the source of truth for "which
    OSCAR service does this resource belong to". Falls back to the
    resource's own name when the label is absent (e.g. non-Knative or
    hand-crafted resources).

    When the Knative CRD is available (`custom` given), a Deployment whose
    base name matches an existing Knative Service is an ACTIVE service, never
    a leftover: Knative recreates it and garbage-collects it on its own. If
    its ConfigMap is missing, the service is degraded and is reported under
    its own category with deletable=False. A ConfigMap or Service whose name
    matches an existing ksvc is likewise not considered orphaned.
    """
    findings = []
    configmaps = core_v1.list_namespaced_config_map(ns).items
    deployments = apps_v1.list_namespaced_deployment(ns).items
    services = core_v1.list_namespaced_service(ns).items

    def service_name_of(obj) -> str:
        labels = obj.metadata.labels or {}
        return labels.get(discovery_label_key, obj.metadata.name)

    cm_names = {cm.metadata.name for cm in configmaps}
    deploy_service_names = {service_name_of(d) for d in deployments}
    ksvc_names = _list_ksvc_names(custom, ns)   # None => Knative unavailable
    active_ksvcs = ksvc_names or set()

    # Orphaned ConfigMaps: no Deployment whose *service name* matches.
    # (The bash version also inspects Deployment envFrom/volumes for
    # configMap references -- worth porting for full parity if you need it.)
    for cm in configmaps:
        if cm.metadata.name == "kube-root-ca.crt":
            continue
        if cm.metadata.name not in deploy_service_names and cm.metadata.name not in active_ksvcs:
            findings.append(Finding(
                category="Possibly orphaned service ConfigMap",
                namespace=ns,
                resource=f"configmap/{cm.metadata.name}",
                detail="No Deployment for this service name -- verify in OSCAR Dashboard/CLI before deleting",
                kind="ConfigMap",
                name=cm.metadata.name,
                labels=cm.metadata.labels or {},
            ))

    # Orphaned Deployments: no ConfigMap named after this Deployment's service name.
    for d in deployments:
        svc_name = service_name_of(d)
        if svc_name in cm_names:
            continue
        if svc_name in active_ksvcs:
            # Live Knative service whose OSCAR ConfigMap is gone: degraded,
            # not orphaned. Reported, but never deletable.
            findings.append(Finding(
                category="Active Knative service with missing OSCAR ConfigMap",
                namespace=ns,
                resource=f"deploy/{d.metadata.name}",
                detail=(
                    f"Knative Service '{svc_name}' exists but ConfigMap '{svc_name}' does not -- "
                    "the service is likely to fail when it scales up. Do NOT delete the Deployment"
                ),
                kind="Deployment",
                name=d.metadata.name,
                labels=d.metadata.labels or {},
                deletable=False,
            ))
        else:
            findings.append(Finding(
                category="Deployment with no associated service ConfigMap",
                namespace=ns,
                resource=f"deploy/{d.metadata.name}",
                detail=f"ConfigMap '{svc_name}' does not exist -- possible leftover from a partially deleted service",
                kind="Deployment",
                name=d.metadata.name,
                labels=d.metadata.labels or {},
            ))

    # Services with no matching Deployment (by service name) and zero endpoints.
    for svc in services:
        svc_name = service_name_of(svc)
        if svc.metadata.name == "oscar" or svc_name in deploy_service_names or svc_name in active_ksvcs:
            continue
        try:
            ep = core_v1.read_namespaced_endpoints(svc.metadata.name, ns)
            has_addresses = any(
                subset.addresses for subset in (ep.subsets or []) if subset.addresses
            )
        except ApiException:
            has_addresses = False
        if not has_addresses:
            findings.append(Finding(
                category="Service with no associated Deployment/endpoints",
                namespace=ns,
                resource=f"svc/{svc.metadata.name}",
                detail="No matching Deployment found and 0 active endpoints",
                kind="Service",
                name=svc.metadata.name,
                labels=svc.metadata.labels or {},
            ))
    return findings


# ---------------------------------------------------------------------------
# 5. PVCs: unbound, or Bound but not mounted by any workload
# ---------------------------------------------------------------------------
def _claim_names(pod_spec) -> set:
    if not pod_spec:
        return set()
    return {
        v.persistent_volume_claim.claim_name
        for v in (pod_spec.volumes or [])
        if v.persistent_volume_claim
    }


def _mounted_pvc_names(core_v1, apps_v1, batch_v1, ns: str) -> set:
    """claimNames referenced by any Pod, Deployment, StatefulSet, Job or CronJob."""
    used = set()
    for pod in core_v1.list_namespaced_pod(ns).items:
        used |= _claim_names(pod.spec)
    for d in apps_v1.list_namespaced_deployment(ns).items:
        used |= _claim_names(d.spec.template.spec)
    for s in apps_v1.list_namespaced_stateful_set(ns).items:
        used |= _claim_names(s.spec.template.spec)
    for j in batch_v1.list_namespaced_job(ns).items:
        used |= _claim_names(j.spec.template.spec)
    for c in batch_v1.list_namespaced_cron_job(ns).items:
        used |= _claim_names(c.spec.job_template.spec.template.spec)
    return used


def find_pvc_issues(
    core_v1: client.CoreV1Api,
    apps_v1: client.AppsV1Api,
    batch_v1: client.BatchV1Api,
    ns: str,
    stale_seconds: int,
    system_names=frozenset(),
):
    """
    Two kinds of finding:
      * "Unbound PVC": phase != Bound.
      * "Unmounted PVC": Bound, older than stale_seconds, and not referenced
        by any Pod/Deployment/StatefulSet/Job/CronJob of the namespace (e.g.
        left behind when the Job that used it finished). PVCs named in
        system_names (the OSCAR platform PVC) are never reported as unmounted.
        If one of them is not Bound it is still reported as "Unbound PVC",
        because a Pending platform PVC is a real problem (e.g. the NFS
        provisioner has no space left), but it is never deletable.

    Unmounted findings are deletable=False: deleting a PVC may destroy data,
    so they are report-only even in enforce mode. The workload listing is
    done lazily, only if some Bound PVC is old enough to be a candidate.
    A failed listing raises instead of silently reporting everything as
    unmounted.
    """
    findings = []
    used = None
    for pvc in core_v1.list_namespaced_persistent_volume_claim(ns).items:
        name = pvc.metadata.name
        labels = pvc.metadata.labels or {}
        phase = pvc.status.phase
        if phase != "Bound":
            findings.append(Finding(
                category="Unbound PVC",
                namespace=ns,
                resource=f"pvc/{name}",
                detail=f"Status: {phase}",
                kind="PersistentVolumeClaim",
                name=name,
                labels=labels,
                deletable=name not in system_names,
            ))
            continue

        if name in system_names:
            continue
        created = pvc.metadata.creation_timestamp
        if created is None:
            continue
        age = (_now() - created).total_seconds()
        if age <= stale_seconds:
            continue  # a PVC is often created moments before the Pod that mounts it

        if used is None:
            used = _mounted_pvc_names(core_v1, apps_v1, batch_v1, ns)
        if name in used:
            continue
        findings.append(Finding(
            category="Unmounted PVC",
            namespace=ns,
            resource=f"pvc/{name}",
            detail=(
                f"Bound, but not mounted by any Pod, Deployment, StatefulSet, Job or CronJob for "
                f"{int(age // 86400)} days -- deleting it may also delete its data "
                "(check the PV reclaim policy)"
            ),
            kind="PersistentVolumeClaim",
            name=name,
            labels=labels,
            deletable=False,
        ))
    return findings


# ---------------------------------------------------------------------------
# 5b. Obsolete Knative Revisions
# ---------------------------------------------------------------------------
def find_obsolete_knative_revisions(custom: client.CustomObjectsApi | None, ns: str):
    """
    A Revision is obsolete when it is not the latestReadyRevisionName of its
    Configuration AND it is not a traffic target of any Knative Service
    (rollback, traffic split). Configurations without a ready revision are
    skipped. Report-only: there is no delete handler for Revisions.
    """
    if custom is None:
        return []
    configs = _list_cr(custom, "serving.knative.dev", "v1", "configurations", ns)
    revisions = _list_cr(custom, "serving.knative.dev", "v1", "revisions", ns)
    ksvcs = _list_cr(custom, "serving.knative.dev", "v1", "services", ns)

    latest_ready = {
        c["metadata"]["name"]: (c.get("status") or {}).get("latestReadyRevisionName")
        for c in configs
    }
    traffic_targets = {
        t["revisionName"]
        for k in ksvcs
        for t in ((k.get("status") or {}).get("traffic") or [])
        if t.get("revisionName")
    }

    findings = []
    for rev in revisions:
        meta = rev["metadata"]
        labels = meta.get("labels") or {}
        config = labels.get("serving.knative.dev/configuration")
        latest = latest_ready.get(config)
        if not latest or meta["name"] == latest or meta["name"] in traffic_targets:
            continue
        findings.append(Finding(
            category="Obsolete Knative Revision",
            namespace=ns,
            resource=f"revision/{meta['name']}",
            detail=(
                f"Not the latest ready revision of configuration '{config}' ({latest}) "
                "and not a traffic target"
            ),
            kind="Revision",
            name=meta["name"],
            labels=labels,
            api_version=rev.get("apiVersion"),
        ))
    return findings


# ---------------------------------------------------------------------------
# 6. Orphaned exposure resources (Ingress / HTTPRoute / Traefik Middleware)
# ---------------------------------------------------------------------------
# Detection rules (deliberately conservative to avoid false positives):
#   * Ingress    -> orphan if it has backends and NONE of the Services it
#                   points to exists in the namespace.
#   * HTTPRoute  -> same rule over rules[].backendRefs (kind Service only).
#                   Cross-namespace backendRefs are treated as "alive" because
#                   they cannot be verified from this namespace.
#   * Middleware -> orphan if no Ingress (annotation), Traefik IngressRoute or
#                   HTTPRoute (ExtensionRef filter) in the namespace references
#                   it, and no other Middleware chains it.
# CRDs (HTTPRoute, Middleware, IngressRoute) may not be installed: a 404 on
# the list call means "not applicable", not an error.
GATEWAY_GROUP, GATEWAY_VERSION = "gateway.networking.k8s.io", "v1"
# Traefik renamed its API group in v3; support both.
TRAEFIK_APIS = (("traefik.io", "v1alpha1"), ("traefik.containo.us", "v1alpha1"))
MW_ANNOTATION = "traefik.ingress.kubernetes.io/router.middlewares"


def _list_cr(custom: client.CustomObjectsApi, group: str, version: str, plural: str, ns: str):
    """List a namespaced custom resource; [] if the CRD is not installed."""
    try:
        return custom.list_namespaced_custom_object(group, version, ns, plural).get("items", [])
    except ApiException as exc:
        if exc.status == 404:
            return []
        raise


def _list_traefik(custom, plural: str, ns: str):
    items = []
    for group, version in TRAEFIK_APIS:
        items += _list_cr(custom, group, version, plural, ns)
    return items


# ---------------------------------------------------------------------------
# Backend extraction
# ---------------------------------------------------------------------------
def _ingress_backends(ing) -> set:
    names = set()
    spec = ing.spec
    if not spec:
        return names
    if spec.default_backend and spec.default_backend.service:
        names.add(spec.default_backend.service.name)
    for rule in spec.rules or []:
        for path in (rule.http.paths if rule.http else []):
            if path.backend and path.backend.service:
                names.add(path.backend.service.name)
    return names


def _httproute_backends(route: dict, ns: str):
    """Returns (local Service names, has_cross_namespace_ref)."""
    local, external = set(), False
    for rule in route.get("spec", {}).get("rules", []) or []:
        for ref in rule.get("backendRefs", []) or []:
            if ref.get("kind", "Service") != "Service" or ref.get("group", "") != "":
                continue
            if ref.get("namespace", ns) != ns:
                external = True
            else:
                local.add(ref["name"])
    return local, external


def _ingressroute_backends(route: dict, ns: str):
    """Returns (local Service names, has_unverifiable_ref). TraefikService refs and
    cross-namespace refs cannot be verified from this namespace."""
    local, unverifiable = set(), False
    for r in route.get("spec", {}).get("routes", []) or []:
        for svc in r.get("services", []) or []:
            if svc.get("kind", "Service") != "Service" or svc.get("namespace", ns) != ns:
                unverifiable = True
            else:
                local.add(svc["name"])
    return local, unverifiable


# ---------------------------------------------------------------------------
# Middleware references
# ---------------------------------------------------------------------------
def _referenced_middlewares(ns, ingresses, ingressroutes, httproutes, middlewares):
    """
    Returns (names, annotation_refs):
      names           -> plain Middleware names referenced via CRDs/chains
      annotation_refs -> raw '<ns>-<name>' tokens from the Ingress annotation
                         (format: '<ns>-<name>@kubernetescrd', comma-separated)
    """
    names, annotation_refs = set(), set()

    for ing in ingresses:
        raw = (ing.metadata.annotations or {}).get(MW_ANNOTATION, "")
        for token in raw.split(","):
            token = token.strip().split("@")[0]
            if token:
                annotation_refs.add(token)

    for ir in ingressroutes:
        for route in ir.get("spec", {}).get("routes", []) or []:
            for mw in route.get("middlewares", []) or []:
                if mw.get("namespace", ns) == ns:
                    names.add(mw["name"])

    for hr in httproutes:
        for rule in hr.get("spec", {}).get("rules", []) or []:
            for flt in rule.get("filters", []) or []:
                ext = flt.get("extensionRef") or {}
                if flt.get("type") == "ExtensionRef" and ext.get("kind") == "Middleware":
                    names.add(ext["name"])

    # A Middleware chained by another Middleware counts as referenced.
    for mw in middlewares:
        for chained in (mw.get("spec", {}).get("chain", {}) or {}).get("middlewares", []) or []:
            names.add(chained["name"])

    return names, annotation_refs


# ---------------------------------------------------------------------------
# Main check
# ---------------------------------------------------------------------------
def find_orphan_exposure(
    core_v1: client.CoreV1Api,
    networking_v1: client.NetworkingV1Api,
    custom: client.CustomObjectsApi,
    ns: str,
):
    findings = []
    service_names = {s.metadata.name for s in core_v1.list_namespaced_service(ns).items}

    ingresses = networking_v1.list_namespaced_ingress(ns).items
    httproutes = _list_cr(custom, GATEWAY_GROUP, GATEWAY_VERSION, "httproutes", ns)
    ingressroutes = _list_traefik(custom, "ingressroutes", ns)
    middlewares = _list_traefik(custom, "middlewares", ns)

    # --- Ingress -----------------------------------------------------------
    for ing in ingresses:
        backends = _ingress_backends(ing)
        if backends and not (backends & service_names):
            findings.append(Finding(
                category="Ingress with no existing backend Service",
                namespace=ns,
                resource=f"ingress/{ing.metadata.name}",
                detail=f"Backend Service(s) {sorted(backends)} do not exist -- "
                       "possible leftover from a partially deleted exposed service",
                kind="Ingress",
                name=ing.metadata.name,
                labels=ing.metadata.labels or {},
            ))

    # --- HTTPRoute ---------------------------------------------------------
    for hr in httproutes:
        meta = hr["metadata"]
        local, external = _httproute_backends(hr, ns)
        if local and not external and not (local & service_names):
            findings.append(Finding(
                category="HTTPRoute with no existing backend Service",
                namespace=ns,
                resource=f"httproute/{meta['name']}",
                detail=f"backendRefs {sorted(local)} do not exist -- "
                       "possible leftover from a partially deleted exposed service",
                kind="HTTPRoute",
                name=meta["name"],
                labels=meta.get("labels") or {},
                api_version=hr.get("apiVersion"),
            ))

    # --- Traefik IngressRoute ----------------------------------------------
    for ir in ingressroutes:
        meta = ir["metadata"]
        local, unverifiable = _ingressroute_backends(ir, ns)
        if local and not unverifiable and not (local & service_names):
            findings.append(Finding(
                category="IngressRoute with no existing backend Service",
                namespace=ns,
                resource=f"ingressroute/{meta['name']}",
                detail=f"Backend Service(s) {sorted(local)} do not exist -- "
                       "possible leftover from a partially deleted exposed service",
                kind="IngressRoute",
                name=meta["name"],
                labels=meta.get("labels") or {},
                api_version=ir.get("apiVersion"),
            ))

    # --- Traefik Middleware ------------------------------------------------
    if middlewares:
        ref_names, ann_refs = _referenced_middlewares(
            ns, ingresses, ingressroutes, httproutes, middlewares
        )
        for mw in middlewares:
            meta = mw["metadata"]
            name = meta["name"]
            if name in ref_names or f"{ns}-{name}" in ann_refs:
                continue
            findings.append(Finding(
                category="Traefik Middleware not referenced by any route",
                namespace=ns,
                resource=f"middleware/{name}",
                detail="No Ingress, IngressRoute, HTTPRoute or Middleware chain in this "
                       "namespace references it (cross-namespace references are not checked)",
                kind="Middleware",
                name=name,
                labels=meta.get("labels") or {},
                api_version=mw.get("apiVersion"),
            ))

    return findings


# ---------------------------------------------------------------------------
# Namespace discovery: is `ns` an OSCAR services namespace?
# ---------------------------------------------------------------------------
def is_oscar_services_namespace(apps_v1: client.AppsV1Api, ns: str, discovery_label_key: str) -> bool:
    """
    Same heuristic as --all-user-namespaces in the bash script: a namespace
    counts as an OSCAR services namespace if it contains at least one
    Deployment carrying the discovery label (by default
    'serving.knative.dev/service', set by Knative Serving on every OSCAR
    synchronous-invocation Deployment).
    """
    deployments = apps_v1.list_namespaced_deployment(ns).items
    return any(discovery_label_key in (d.metadata.labels or {}) for d in deployments)
