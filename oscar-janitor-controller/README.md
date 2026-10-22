# oscar-janitor-controller

Kubernetes controller (event-driven) version of `oscar-janitor.sh`, built
with [kopf](https://kopf.readthedocs.io/).

## Design

This is a **hybrid** controller, not a pure event reactor:

1. **Periodic resync** (`@kopf.timer` on `Namespace` objects, every
   `OSCAR_RESYNC_INTERVAL_SECONDS`) runs the full set of checks against
   every OSCAR services namespace. This is the safety net: some garbage
   (e.g. a Job that has aged past its TTL) doesn't originate from any single
   Kubernetes event, it just accumulates over time, so it needs a sweep.
   This is the direct equivalent of running
   `oscar-janitor.sh --all-user-namespaces` on a cron.

2. **Event-driven fast path** (`@kopf.on.event`) reacts immediately to the
   events that most commonly leave orphaned resources behind (a Deployment
   or ConfigMap being deleted, a Job in a terminal condition), instead of
   waiting for the next resync tick. These are deliberately *stateless*
   event handlers, not `@kopf.on.delete` / `@kopf.on.field`: those are
   persistent, so kopf adds a finalizer / progress annotations to every
   object it watches. Since every Deployment and ConfigMap of the cluster is
   watched, a controller that is down would leave them undeletable, and the
   `on.delete` handler would run while the object is still `Terminating`,
   before the orphan it leaves behind is visible. Event-triggered reconciles
   of the same namespace are debounced (`OSCAR_EVENT_DEBOUNCE_SECONDS`,
   default 5s); whatever is skipped is picked up by the periodic resync.

Both paths call the same `reconcile_namespace()` function, which runs the
same checks as the bash script's `audit_namespace()`.

## Mapping from oscar-janitor.sh

| oscar-janitor.sh                                            | controller                                                          |
|---------------------------------------------------------------|----------------------------------------------------------------------|
| `audit_namespace()` (bash function)                            | `reconcile.reconcile_namespace()`                                    |
| Checks 1-7 (`jq`/`kubectl` pipelines)                          | `checks.py` (one function per check, using the `kubernetes` client)  |
| `--all-user-namespaces` discovery                              | `checks.is_oscar_services_namespace()`, same label heuristic         |
| CLI flags / `--config` JSON                                    | environment variables (`config.py`), settable via the Deployment env |
| "never deletes automatically", writes `cleanup-commands.sh`    | `OSCAR_JANITOR_MODE=dry-run` (default): findings become Kubernetes `Warning` Events instead of markdown, nothing is deleted |
| n/a (one-shot process)                                          | `OSCAR_JANITOR_MODE=enforce`: deletes what's flagged **and allow-listed** (see Safety below), plus `Normal` Events as an audit trail |
| `reduced-report.md` / `extended-report.md` / `report.json`     | not produced by the controller -- for a human-readable point-in-time report, keep running `oscar-janitor.sh` manually or on a cron; the controller is for continuous reconciliation, not reporting |

Not yet ported: the OSCAR Manager API cross-check (the optional step 0/8 of the bash script).
The `OSCAR_API_*` variables are read by `config.py` but not used yet.

### Detection criteria (kept in sync with `oscar-janitor.sh`)

- **Jobs**: terminal condition (`Complete` or `Failed`), finished more than
  `OSCAR_STALE_JOB_DAYS` ago, no own `ttlSecondsAfterFinished`. A `Failed`
  Job never gets `status.completionTime`, so its finish time is the
  `lastTransitionTime` of the `Failed` condition.
- **Pods**: `Succeeded`/`Failed`/`Evicted` only once older than the same
  threshold (so the logs of recent invocations are never flagged);
  `CrashLoopBackOff` by restart count.
- **ConfigMaps / Deployments / Services**: matched by the OSCAR service base
  name (`serving.knative.dev/service`). A Deployment of a live Knative
  Service is never a leftover; if its ConfigMap is missing it is reported as
  *Active Knative service with missing OSCAR ConfigMap* and is never
  deletable.
- **PVCs**: `Unbound`, or `Bound` but not mounted by any
  Pod/Deployment/StatefulSet/Job/CronJob for longer than the threshold
  (`OSCAR_PVC_SYSTEM_NAMES`, default `oscar-pvc`, are excluded). Unmounted
  PVC findings are report-only: deleting a PVC may destroy data.
- **Knative Revisions**: not the latest ready one of its Configuration and
  not a traffic target of any Knative Service. Report-only.
- **Ingress / HTTPRoute / Traefik IngressRoute / Middleware**: no backend
  Service left, or Middleware not referenced by any route. Report-only; a missing CRD means
  "not applicable".

Every check runs independently: if one fails (e.g. a missing RBAC verb) it
is logged as an error and the others still run.

## Safety in `enforce` mode

Three independent layers, on top of defaulting to `dry-run`:

1. **Per-kind allowlist** (`OSCAR_ENFORCE_ALLOWED_KINDS`, default `Job,Pod`):
   only these kinds are ever auto-deleted. A finding on a `Deployment`,
   `Service`, `ConfigMap` or `PersistentVolumeClaim` is still reported as an
   Event, but the controller will never delete it on its own unless you
   explicitly add that kind to the list -- those are more expensive to
   recreate than a stale Job/Pod.
2. **Protection label** (`OSCAR_PROTECT_LABEL_KEY`, default
   `oscar-janitor.io/protect`): set to `"true"` on a `Namespace`, it skips
   that whole namespace; set on an individual resource, it skips just that
   resource. Skipped entirely means not even reported, in any mode.
3. **RBAC scope**: the `ClusterRole` in `deploy/rbac.yaml` only grants
   `delete` on the kinds the checks can flag -- nothing broader.

On top of these layers, an individual finding can be marked non-deletable
(`Finding.deletable = False`): it is reported but never deleted, even in
`enforce` mode and even if its kind is allow-listed. Used for *Unmounted PVC*
(data) and *Active Knative service with missing OSCAR ConfigMap* (a live
service). Revisions, Ingresses, HTTPRoutes and Middlewares have no delete
handler at all.

Recommended rollout: deploy in `dry-run`, watch
`kubectl get events -A --field-selector reason=OscarJanitorFinding -w` for a
while, and only then switch `OSCAR_JANITOR_MODE` to `enforce` -- starting
with the default allowlist (`Job,Pod`), before ever adding
`Deployment`/`PersistentVolumeClaim` to it.

## High availability / leader election

`deploy/deployment.yaml` runs 2 replicas with pod anti-affinity and a
`PodDisruptionBudget`. With more than 1 replica, kopf needs a
`ClusterKopfPeering` object to elect a single active leader -- otherwise every
replica would react to the same event independently, racing to delete the
same resources.

kopf elects by **priority**: the replica with the highest priority works, the
others pause (`Pausing operations in favour of ...`) and resume when the
leader's peering entry expires (`lifetime`, 60s by default). Replicas with the
**same** priority elect nobody: kopf logs `Possibly conflicting operators
with the same priority` and pauses *all* of them, including itself, so
nothing is reconciled. That is why `entrypoint.sh` gives every replica a
different `--priority`: its start time in milliseconds (the newest replica
leads, so a rolling update hands over by itself). Override it with
`OSCAR_JANITOR_PRIORITY=<int>` if you want to pin a preferred leader.

```bash
kubectl apply -f deploy/kopf-peering-crd.yaml   # CRDs, apply once per cluster
kubectl apply -f deploy/kopf-peering.yaml       # the ClusterKopfPeering instance
```

The `--peering=oscar-janitor` and `--priority` flags are set in
`entrypoint.sh` (the image's `ENTRYPOINT`), matching `deploy/kopf-peering.yaml`'s
name. To see who is leading: `kubectl get clusterkopfpeering oscar-janitor -o yaml`
lists every live peer with its priority.

## Container security

- Runs as non-root (uid/gid `10001`, set both in the image and in the
  Deployment's `securityContext`).
- `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`,
  all Linux capabilities dropped. An `emptyDir` is mounted at `/tmp` since
  Python/kopf still need a writable temp dir even with a read-only rootfs.
- `seccompProfile: RuntimeDefault`.
- Pin the image to a digest in production (`image: ...@sha256:...`), not
  `:latest` as in the example manifest, and scan it in CI (Trivy/Grype).

## Health checks

The image's `entrypoint.sh` adds `--liveness=http://0.0.0.0:8080/healthz`,
and `deploy/deployment.yaml` wires that into `livenessProbe`/`readinessProbe`
on port `8080`. Without this, Kubernetes has no way to detect a stuck watch
stream that never reconnects.

## Deploy on Kind

Kind's node runs its own containerd, isolated from your host's `docker
build` -- an image only built locally is invisible to it until you load it
explicitly. Full sequence, in order:

```bash
# 1. Build the image locally
docker build -t oscar-janitor-controller:latest .

# 2. Load it into the Kind node(s) -- replace <cluster-name> with yours
#    (run `kind get clusters` if you're not sure; "kind" is the default)
kind load docker-image oscar-janitor-controller:latest --name <cluster-name>

# 3. RBAC
kubectl apply -f deploy/rbac.yaml

# 4. Peering CRDs + instance -- REQUIRED before the Deployment, since
#    deploy/deployment.yaml runs 2 replicas and the image's entrypoint
#    always passes --peering=oscar-janitor. Skipping this does NOT crash the
#    pod: kopf starts with every watch-stream paused and stays silent
#    (INFO level) until the ClusterKopfPeering object exists.
kubectl apply -f deploy/kopf-peering-crd.yaml
kubectl apply -f deploy/kopf-peering.yaml

# 5. The controller itself
kubectl apply -f deploy/deployment.yaml
```

Then check it's actually running before looking for findings:

```bash
kubectl get pods -n oscar -l app=oscar-janitor-controller
kubectl logs -n oscar -l app=oscar-janitor-controller -f
```

**Findings show up as Events on the flagged resource itself**, in its own
namespace -- not on the `Namespace` object. So instead of
`-n oscar-svc --field-selector reason=...` on the namespace, look at the
namespace's events in general, or describe the specific resource:

```bash
kubectl get events -n oscar-svc --field-selector reason=OscarJanitorFinding
kubectl describe job garbage-job-completed-1 -n oscar-svc   # example
```

Findings are also logged (`logger.warning(...)`), so `kubectl logs` works
as a reliable fallback regardless of any Event/namespace subtlety --
useful as the first thing to check when in doubt.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `kubectl get pods -n oscar` shows `ImagePullBackOff` / `ErrImageNeverPull` | Image built with `docker build` but never loaded into the Kind node | `kind load docker-image oscar-janitor-controller:latest --name <cluster-name>`, then `kubectl rollout restart deployment/oscar-janitor-controller -n oscar` |
| Pod in `CrashLoopBackOff`, logs mention `ClusterKopfPeering` / `the CRD ... is not registered` | `deploy/kopf-peering-crd.yaml` / `kopf-peering.yaml` not applied before the Deployment | Apply both (step 4 above), then restart the Deployment |
| Pod `Running`, no crash, but no findings anywhere | Test resources don't actually look like an OSCAR namespace to the discovery heuristic, or nothing has crossed the TTL yet | Confirm the namespace has a Deployment labeled `serving.knative.dev/service` (`generate-garbage.sh deploy` creates one); check `OSCAR_STALE_JOB_DAYS` isn't higher than how old your test Jobs actually are |
| Findings logged (`kubectl logs`) but no Events visible | Looking for them on the wrong object/namespace | Events are per-resource now (see above) -- `kubectl get events -n <ns>` without the `Namespace`-object assumption, or `kubectl describe <kind>/<name> -n <ns>` |
| Pod restarts once early on (`Restart Count: 1`), events show `Liveness probe failed: ... connection refused` followed by `Killing` | kopf's startup (auth + API discovery + peering handshake) can take 60-90s; a short `initialDelaySeconds` on the liveness probe can kill it mid-init | Already fixed via a `startupProbe` in `deploy/deployment.yaml` (liveness/readiness are only evaluated after it succeeds) -- if you generated your manifests before this fix, re-`kubectl apply -f deploy/deployment.yaml` |
| Logs show `Possibly conflicting operators with the same priority: [<Peer ...>]`, repeated every ~30s, and no `finding(s)` lines ever appear | Two live replicas with the **same priority** (`priority=0` in the peer list): kopf pauses all of them, including itself. A single warning right after a rollout is normal (the old pod's entry expires after `lifetime=60s`) | Make sure the image runs `entrypoint.sh` (distinct `--priority` per replica). As an immediate workaround: `kubectl scale deploy oscar-janitor-controller -n oscar --replicas=1` |
| Logs full of `Forbidden ... cannot patch resource "..."` on objects unrelated to OSCAR (`kube-system`, `knative-serving`, `minio`, `default`...), sometimes followed by `Handler '...' is cancelled. Will escalate.` | Persistent kopf handlers (`on.delete`, `on.field`) make kopf write finalizers / progress annotations on every object it watches. This controller uses stateless `@kopf.on.event` handlers for Deployments, ConfigMaps and Jobs, so only `namespaces` keep `patch`/`update` in `deploy/rbac.yaml`. If this error comes back, a persistent handler was added somewhere | Prefer making the new handler `on.event`; otherwise add `patch`/`update` for that resource in `deploy/rbac.yaml` and `kubectl apply` it again (no image rebuild or pod restart needed) |
| `kubectl describe <kind>/<name> -n <ns>` shows `Events: <none>` for a resource you just created (e.g. testing `generate-garbage.sh configmaps` in isolation) | No reactive handler exists for *creation* of ConfigMaps/Deployments/PVCs -- only for their *deletion*, and for Job state transitions (Complete/Failed). A newly created orphaned resource is only picked up on the next periodic resync tick (up to `OSCAR_RESYNC_INTERVAL_SECONDS`, 600s/10min by default) | Either wait for the next tick, delete/recreate any resource in that namespace to trigger a reactive reconcile (e.g. `kubectl delete configmap x -n ns`, which reconciles the whole namespace, not just `x`), or lower `OSCAR_RESYNC_INTERVAL_SECONDS` for testing (plain env var change, no rebuild) |
| `Forbidden` errors in the logs when listing/deleting a resource | RBAC not applied, or applied after the Deployment already started with a stale token | Re-apply `deploy/rbac.yaml`, then restart the Deployment |
| Pod `Running`, `/healthz` answers 200, but the log stops after `Initial authentication has finished` and no timer/handler ever runs | The `ClusterKopfPeering` object named in `--peering` does not exist (only the CRDs do). kopf starts every watch-stream paused (`Pausing the watch-stream ... (blockers: oscar-janitor@None)`, visible only with `KOPF_RUN_VERBOSE=true`) and resumes when the object is created | `kubectl apply -f deploy/kopf-peering.yaml` (no restart needed) |
| Deployments/ConfigMaps/Jobs still carry `kopf.zalando.org/KopfFinalizerMarker` after upgrading from a version that used `@kopf.on.delete`, and `kubectl delete` on them hangs | The old persistent handlers added the finalizer; the new stateless `on.event` handlers never add one, but nothing removes the old ones (kopf could try, but it needs `patch`, which the new `rbac.yaml` no longer grants on those kinds) | One-off cleanup, **before** starting the new controller: `for kind in deployments configmaps jobs; do kubectl get "$kind" -A -o json \| jq -r '.items[] \| select((.metadata.finalizers // []) \| index("kopf.zalando.org/KopfFinalizerMarker")) \| "\(.metadata.namespace) \(.metadata.name)"' \| while read -r ns name; do rest=$(kubectl get "$kind" "$name" -n "$ns" -o json \| jq -c '(.metadata.finalizers // []) - ["kopf.zalando.org/KopfFinalizerMarker"]'); kubectl patch "$kind" "$name" -n "$ns" --type=merge -p "{\"metadata\":{\"finalizers\":$rest}}"; done; done` |

## Local development

```bash
pip install -r requirements.txt
export PYTHONPATH=src
export OSCAR_JANITOR_MODE=dry-run
kopf run -m oscar_janitor.handlers --all-namespaces
# requires a working kubeconfig pointing at your test cluster
```

## Notes for the thesis writeup

- This intentionally keeps `oscar-janitor.sh` as a complementary tool
  rather than deleting it: it's a better fit for an admin who wants a
  human-readable point-in-time report before manually deciding what to
  clean up, which the controller (by design) doesn't produce.
- The `resyncPeriod` + event-handler combination mirrors exactly how
  `client-go`/`controller-runtime` informers work under the hood (a watch
  stream plus a periodic full list as a safety net against missed events),
  which is worth calling out explicitly as the justification for not
  building a pure event-only reactor.
- Still open as "future work" if there's time left in the thesis: a CRD to
  configure per-namespace overrides instead of one global env-var config,
  and Prometheus metrics for findings/cleanups (kopf exposes hooks for
  custom metrics, but nothing is wired up yet in this skeleton).
- Not yet covered: a test suite. `checks.py` is pure functions given
  `kubernetes.client` objects, so unit tests with mocked API responses are
  the natural next step, and the scenarios in `generate-garbage.sh` are a
  ready-made source of test fixtures to port.
