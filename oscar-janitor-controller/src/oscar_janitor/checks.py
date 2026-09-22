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


def _now():
    return datetime.now(timezone.utc)


# ---------------------------------------------------------------------------
# 1. Stale invocation Jobs
# ---------------------------------------------------------------------------
def find_stale_jobs(batch_v1: client.BatchV1Api, ns: str, stale_seconds: int):
    """
    Mirrors the bash fix: only flag Jobs that
      1. reached a terminal condition (Complete or Failed in status.conditions),
      2. have a real completionTime,
      3. are older than stale_seconds,
      4. do NOT already carry their own ttlSecondsAfterFinished (Kubernetes
         will garbage-collect those on its own).
    This correctly ignores active and Kueue-suspended (spec.suspend=True)
    Jobs, which have neither conditions nor completionTime.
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

        completion_time = job.status.completion_time
        if completion_time is None:
            continue

        age = (_now() - completion_time).total_seconds()
        if age <= stale_seconds:
            continue

        status_label = "Complete" if is_complete else "Failed"
        findings.append(Finding(
            category=f"Final invocation job ({status_label})",
            namespace=ns,
            resource=f"job/{job.metadata.name}",
            detail=(
                f"Completed {int(age // 86400)} days ago ({completion_time.isoformat()}) -- "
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
def find_bad_pods(core_v1: client.CoreV1Api, ns: str, crashloop_threshold: int):
    findings = []
    pods = core_v1.list_namespaced_pod(ns).items
    for pod in pods:
        phase = pod.status.phase
        reason = pod.status.reason or ""

        if phase in ("Failed", "Succeeded") or reason == "Evicted":
            findings.append(Finding(
                category=f"Residual invocation Pod ({phase}{'/' + reason if reason else ''})",
                namespace=ns,
                resource=f"pod/{pod.metadata.name}",
                detail="Terminated Pod from an OSCAR execution that still exists",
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
def find_orphan_configmaps_and_deploy_svc(
    core_v1: client.CoreV1Api,
    apps_v1: client.AppsV1Api,
    ns: str,
    discovery_label_key: str = "serving.knative.dev/service",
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

    # Orphaned ConfigMaps: no Deployment whose *service name* matches.
    # (The bash version also inspects Deployment envFrom/volumes for
    # configMap references -- worth porting for full parity if you need it.)
    for cm in configmaps:
        if cm.metadata.name == "kube-root-ca.crt":
            continue
        if cm.metadata.name not in deploy_service_names:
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
        if svc_name not in cm_names:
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
        if svc.metadata.name == "oscar" or svc_name in deploy_service_names:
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
# 5. Unbound PVCs
# ---------------------------------------------------------------------------
def find_unbound_pvcs(core_v1: client.CoreV1Api, ns: str):
    findings = []
    pvcs = core_v1.list_namespaced_persistent_volume_claim(ns).items
    for pvc in pvcs:
        phase = pvc.status.phase
        if phase != "Bound":
            findings.append(Finding(
                category="Unbound PVC",
                namespace=ns,
                resource=f"pvc/{pvc.metadata.name}",
                detail=f"Status: {phase}",
                kind="PersistentVolumeClaim",
                name=pvc.metadata.name,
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
