"""
Configuration for oscar-janitor-controller.

Mirrors oscar-janitor.sh's flags/config file, but read from environment
variables (the idiomatic way to configure a controller Deployment), so the
same knobs can be set via a ConfigMap mounted as env vars.
"""
import os
from dataclasses import dataclass


def _bool(name: str, default: bool) -> bool:
    val = os.environ.get(name)
    if val is None:
        return default
    return val.strip().lower() in ("1", "true", "yes", "on")


def _int(name: str, default: int) -> int:
    val = os.environ.get(name)
    return int(val) if val else default


@dataclass(frozen=True)
class Config:
    # Namespace where the OSCAR manager runs; always excluded from discovery.
    manager_namespace: str = os.environ.get("OSCAR_MANAGER_NAMESPACE", "oscar")

    # Label used to recognize an OSCAR services namespace, same heuristic as
    # --all-user-namespaces in oscar-janitor.sh: any namespace containing a
    # Deployment with this label is treated as an OSCAR services namespace.
    discovery_label_key: str = os.environ.get(
        "OSCAR_DISCOVERY_LABEL_KEY", "serving.knative.dev/service"
    )

    # Optional exact-match label selector for namespaces themselves
    # (key=value). If set, overrides discovery_label_key entirely, same as
    # --namespace-label-selector.
    namespace_label_selector: str = os.environ.get("OSCAR_NAMESPACE_LABEL_SELECTOR", "")

    # Thresholds, same semantics as the bash script.
    stale_job_days: int = _int("OSCAR_STALE_JOB_DAYS", 3)
    crashloop_restart_threshold: int = _int("OSCAR_CRASHLOOP_THRESHOLD", 5)

    # How often the periodic full resync runs per namespace (seconds).
    # This is the "safety net" that catches garbage that doesn't originate
    # from a delete event (e.g. a Job aging past its TTL).
    resync_interval_seconds: int = _int("OSCAR_RESYNC_INTERVAL_SECONDS", 600)

    # Minimum seconds between two event-triggered reconciles of the SAME
    # namespace (leading-edge debounce: deleting 10 ConfigMaps at once must
    # not trigger 10 full reconciles). Anything skipped is still picked up by
    # the periodic resync.
    event_debounce_seconds: int = _int("OSCAR_EVENT_DEBOUNCE_SECONDS", 5)

    # PVCs that belong to the OSCAR platform itself (comma-separated names).
    # They are mounted by the services but would look "unmounted" in a
    # namespace with no services, so they are never reported as unmounted.
    pvc_system_names: frozenset = frozenset(
        n.strip()
        for n in os.environ.get("OSCAR_PVC_SYSTEM_NAMES", "oscar-pvc").split(",")
        if n.strip()
    )

    # "dry-run" (default): only reports findings as Kubernetes Events, never
    # deletes anything -- same safety philosophy as oscar-janitor.sh.
    # "enforce": actually deletes what the checks flag, subject to the
    # safeguards below.
    mode: str = os.environ.get("OSCAR_JANITOR_MODE", "dry-run")

    # In enforce mode, only these resource kinds are actually deleted; any
    # other kind is still reported as a finding/Event but never removed.
    # Defaults to the "cheapest to recreate" kinds only -- Deployments and
    # PVCs are deliberately excluded by default since removing them is
    # harder to undo. Comma-separated list of Kubernetes Kind names.
    enforce_allowed_kinds: frozenset = frozenset(
        k.strip()
        for k in os.environ.get("OSCAR_ENFORCE_ALLOWED_KINDS", "Job,Pod").split(",")
        if k.strip()
    )

    # A resource (or the whole namespace, if set on the Namespace object)
    # carrying this label set to "true" is always reported but never
    # deleted, regardless of enforce_allowed_kinds.
    protect_label_key: str = os.environ.get("OSCAR_PROTECT_LABEL_KEY", "oscar-janitor.io/protect")

    # Peering object name for kopf's leader election, used with `kopf run
    # --peering=<name>` when running more than one replica. Only read here
    # so it's in one place; the actual flag is passed on the container args.
    peering_name: str = os.environ.get("OSCAR_PEERING_NAME", "oscar-janitor")

    # Optional OSCAR Manager API cross-check, same as -a/-u/-p.
    api_url: str = os.environ.get("OSCAR_API_URL", "")
    api_user: str = os.environ.get("OSCAR_API_USER", "")
    api_pass: str = os.environ.get("OSCAR_API_PASS", "")


def load_config() -> Config:
    return Config()
