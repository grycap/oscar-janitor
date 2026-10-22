# Audit of unused resources in OSCAR


## `oscar-janitor.sh` (for OSCAR - GRyCAP/UPV)

Specifically for clusters running OSCAR (https://oscar.grycap.net/)
(Open Source Serverless Computing, GRyCAP - Universitat Politecnica de València). OSCAR deploys each service in a services namespace (default `oscar-svc`) as a ConfigMap (FDL definition) + Deployment/Service (synchronous invocation) and creates a Kubernetes Job for each asynchronous invocation. This script looks for:

- Completed invocation Jobs that are old enough to clean up. A Job is only
  flagged if it has actually reached a **terminal state** (`Complete` or
  `Failed`, read from `status.conditions`) *and* its finish time is older
  than the configured TTL. The finish time is `status.completionTime` for
  `Complete` Jobs and the `lastTransitionTime` of the `Failed` condition for
  failed ones (Kubernetes never sets `completionTime` on a failed Job). Jobs that are still
  active, or currently **suspended by Kueue** (`spec.suspend: true`, used by
  OSCAR to hold an invocation until there are free resources to admit it),
  are never misreported as failed. Jobs that already carry their own
  `spec.ttlSecondsAfterFinished` are skipped too, since Kubernetes will
  garbage-collect them on its own.
- Residual pods from those jobs (Completed/Failed/Evicted) **and pods stuck in
  CrashLoopBackOff** (detected via `containerStatuses[].state.waiting.reason`,
  not via `status.phase`, since a crashlooping pod still reports as `Running`)
- ConfigMaps/Deployments/Services without an active OSCAR service behind them.
  Resources are matched by the OSCAR service *base name*
  (`serving.knative.dev/service` label), because Knative adds revision
  suffixes (`foo-00001-deployment`); `kube-root-ca.crt` is ignored. A live
  Knative service whose ConfigMap is missing is reported separately
  (*Active Knative service with missing OSCAR ConfigMap*).
- Knative Revisions that are no longer the latest in their configuration and
  are not a traffic target
- PVCs that are not bound, or Bound but not mounted by any workload
- Orphaned exposure resources: Ingress, Gateway API HTTPRoute and Traefik
  IngressRoute whose backend Services no longer exist, and Traefik Middleware
  that no route references (missing CRDs are skipped)
- (Optional) Cross-check against the OSCAR API (`GET /system/services`) to confirm with certainty which services are still active, instead of relying on heuristics

It can audit a single services namespace (as before) or, with
`--all-user-namespaces`, auto-discover and audit **every** OSCAR services
namespace in the cluster in one run — useful for multi-tenant deployments
where different users/teams each get their own namespace.

Outputs: `reduced-report.md`, `extended-report.md`, **`report.json`** and
`cleanup-commands.sh`. It never deletes anything automatically.

Only requires `bash`, `kubectl` and `jq` — no GNU-specific `date` usage, so it
runs the same on Linux and macOS/BSD.

```bash
chmod +x oscar-janitor.sh
./oscar-janitor.sh                          # assumes namespace oscar-svc, all checks
./oscar-janitor.sh -s oscar-svc -j 1        # jobs lasting more than 1 day
./oscar-janitor.sh -r 3                     # flag CrashLoopBackOff from 3 restarts onward (default: 5)
./oscar-janitor.sh -a https://oscar.mydomain.com -u oscar -p ****   # with API cross-checking
./oscar-janitor.sh --no-json                # omit report.json
./oscar-janitor.sh --all-user-namespaces    # audit every OSCAR services namespace found
```

### Auditing multiple namespaces (`--all-user-namespaces`)

By default the script audits a single services namespace (`-s`, `oscar-svc`
unless changed). With `--all-user-namespaces` it instead discovers and loops
over every OSCAR services namespace in the cluster, aggregating all findings
into the same reports (each finding row includes the namespace it belongs
to).

Namespace discovery works like this:

1. If `--namespace-label-selector SEL` is given, the script simply runs
   `kubectl get ns -l SEL` and uses whatever comes back.
2. Otherwise, it looks for namespaces containing at least one Deployment
   labeled `serving.knative.dev/service` — the label Knative Serving sets on
   every Deployment it creates for an OSCAR synchronous-invocation service.
3. The manager namespace (`-m`, `oscar` by default) is always excluded.
4. `--namespace-pattern REGEX` can be added on top of either method to
   further filter the discovered namespace names (bash extended-regex
   matching).
5. If nothing is discovered, it falls back to the configured `-s` namespace
   (with a warning) instead of failing outright.

```bash
./oscar-janitor.sh --all-user-namespaces
./oscar-janitor.sh --all-user-namespaces --namespace-label-selector "team=data"
./oscar-janitor.sh --all-user-namespaces --namespace-pattern '^oscar-svc-'
```

> The default discovery heuristic assumes services are deployed via Knative
> Serving (as OSCAR does for synchronous invocations). If your cluster uses a
> different convention for OSCAR/user namespaces, use
> `--namespace-label-selector` or `--namespace-pattern` to match it instead.

### Configuration file (`--config`)

It allows you to specify what to audit without having to repeat flags each time. See
`oscar-janitor.config.example.json`:

```bash
cp oscar-janitor.config.example.json my-config.json
# Edit my-config.json as desired
./oscar-janitor.sh --config my-config.json
```

```json
{
  "services_namespace": "oscar-svc",
  "manager_namespace": "oscar",
  "stale_job_days": 3,
  "crashloop_restart_threshold": 5,
  "emit_json": true,
  "all_user_namespaces": false,
  "namespace_label_selector": "",
  "namespace_pattern": "",
  "api": { "url": "", "user": "", "pass": "" },
  "checks": {
    "jobs": true,
    "pods": true,
    "configmaps": true,
    "deploy_svc": true,
    "knative": true,
    "pvcs": true,
    "exposure": true
  }
}
```

**Priority: CLI flags > configuration file > default values.**
For example, `--config mi-config.json -j 1` uses everything from `mi-config.json`
but forces `stale_job_days=1`.

You can also select what to audit directly via CLI without a file, using `--checks`
(comma-separated list; completely replaces what the config says):

```bash
./oscar-janitor.sh --checks jobs,pods
```

### Testing with synthetic garbage

`generate-garbage.sh` creates disposable test resources (completed/failed Jobs,
unbound PVCs, orphaned ConfigMaps, Deployments/Services and exposure resources,
plus healthy *control* resources that must never be reported) in
`oscar-svc` plus two additional test namespaces
(`oscar-svc-team-a`, `oscar-svc-team-b`), so `--all-user-namespaces` has
something real to discover and audit:

```bash
./generate-garbage.sh                      # generate garbage in all 3 namespaces
./oscar-janitor.sh --all-user-namespaces -j 0   # -j 0: freshly created Jobs/Pods/PVCs count as old
./generate-garbage.sh clean-ns              # remove test resources and namespaces
./generate-garbage.sh exposure              # only Ingress/HTTPRoute/IngressRoute/Middleware cases
./generate-garbage.sh knative               # opt-in, needs Knative Serving
```
