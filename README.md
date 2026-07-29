# Audit of unused resources in OSCAR


## `oscar-janitor.sh` (for OSCAR - GRyCAP/UPV)

Specifically for clusters running OSCAR (https://oscar.grycap.net/)
(Open Source Serverless Computing, GRyCAP - Universitat Politecnica de València). OSCAR deploys each service in the `oscar-svc` namespace as a ConfigMap (FDL definition) + Deployment/Service (synchronous invocation) and creates a Kubernetes Job for each asynchronous invocation. This script looks for:

- Completed and old invocation jobs (the main source of garbage in OSCAR)
- Residual pods from those jobs (Completed/Failed/Evicted) **and pods stuck in
  CrashLoopBackOff** (detected via `containerStatuses[].state.waiting.reason`,
  not via `status.phase`, since a crashlooping pod still reports as `Running`)
- ConfigMaps/Deployments/Services without an active OSCAR service behind them
- Knative Revisions that are no longer the latest in their configuration
- PVCs without binding in the service namespace
- (Optional) Cross-check against the OSCAR API (`GET /system/services`) to confirm with certainty which services are still active, instead of relying on heuristics

Outputs: `reduced-report.md`, `extended-reporte.md`, **`report.json`** y
`cleanup-commands.sh`.

```bash
chmod +x oscar-janitor.sh
./oscar-janitor.sh                          # assumes namespace oscar-svc, all checks
./oscar-janitor.sh -s oscar-svc -j 1        # jobs lasting more than 1 day
./oscar-janitor.sh -r 3                     # flag CrashLoopBackOff from 3 restarts onward (default: 5)
./oscar-janitor.sh -a https://oscar.mydomain.com -u oscar -p ****   # with API cross-crossing
./oscar-janitor.sh --no-json                # omit report.json
```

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
  "stale_job_days": 3,
  "crashloop_restart_threshold": 5,
  "emit_json": true,
  "api": { "url": "", "user": "", "pass": "" },
  "checks": {
    "jobs": true,
    "pods": true,
    "configmaps": true,
    "deploy_svc": true,
    "knative": true,
    "pvcs": true
  }
}
```

**Priority: CLI flags > configuration file > default values.**
For example, `--config mi-config.json -j 1` use everything from `mi-config.json`
but forces `stale_job_days=1`.

You can also select what to audit directly via CLI without a file, using `--checks` 
(comma-separated list; completely replaces what the config says):

```bash
./oscar-janitor.sh --checks jobs,pods
```
