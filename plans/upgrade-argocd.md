# Implementation Plan: Upgrade ArgoCD 7.3.6 → 10.20.4

## Overview

Upgrade the self-managed ArgoCD installation from chart `7.3.6` (Argo CD `v2.11.4`) to chart `10.20.4` (Argo CD `v3.6.4`, the latest release as of 2026-12-02) in five version hops. A hardening phase runs first to defuse the two failure modes that caused the reverted 2024 and Feb-2025 upgrade attempts, plus the self-management hazards. A dedicated final phase migrates resource tracking from labels to annotations and restores auto-sync.

Hops: `7.3.6` → **P1** `7.9.1` (v2.14.11) → **P2** `8.6.4` (v3.1.8) → **P3** `9.7.1` (v3.4.4) → **P4** `10.11.7` (v3.5.7) → **P5** `10.20.4` (v3.6.4)

Each hop lands on the newest chart for that Argo CD minor. argo-helm does not publish a chart for every upstream patch (for example, 3.4 stops at v3.4.6 and 3.5 at v3.5.7), so the intermediate hops are not the newest upstream patches. That is fine because they are transit versions only.

## Planning Profile

- Executor: Smart
- Detail: Standard
- Mode: Phased (7 phases)

## Global Context

- ArgoCD self-manages through `charts/root-app/templates/argo-cd.yaml`, which points an Application at `charts/argo-cd` in this repo at `targetRevision: HEAD`. `root-app` (auto-sync, `selfHeal: true`, `prune: true`) owns that Application, so manual `kubectl` edits to the `argo-cd` Application are reverted. Change it through git only.
- Helm release `argo-cd` lives in namespace `default` (not `argocd`). `argocdNamespace: default` in `charts/root-app/values.yaml:1`.
- The Application owns all 3 argoproj CRDs (`crds.install: true`, `helm.sh/resource-policy: keep`).
- Cluster: k3s `v1.36.2+k3s1`, HA with embedded etcd across control-plane nodes `opl01`, `opl04`, `opl05`. Traefik is the default IngressClass.
- Chart `kubeVersion` is `>=1.25.0-0` for every version on this path. Kubernetes imposes no constraint.
- **`kubectl get app` resolves to Rancher's `apps.catalog.cattle.io`, not ArgoCD.** Always use `applications.argoproj.io` (or the plural `applications`, which resolves correctly) in commands.
- 21 Applications exist; **17 have `automated.prune: true` and `selfHeal: true`**.
- No OIDC/Dex (`admin.enabled: true`, `policy.csv` and `policy.default` both empty), no ApplicationSets, no redis-ha, no `ApplyOutOfSyncOnly` on any app, no UI extensions, no CMP sidecars or vault plugin, no OpenTelemetry config, no GnuPG, no impersonation.
- `argocd-cm` has no `application.resourceTrackingMethod` key, so tracking is label-based via `application.instanceLabelKey: argocd.argoproj.io/instance`.
- **Something outside Argo CD reads the tracking label:** `charts/root-app/templates/alloy.yaml:111-133` maps the `argocd.argoproj.io/instance` label (on pods, deployments, statefulsets, daemonsets and jobs) to the `argocd.application.name` telemetry tag. Pure `annotation` tracking would stop applying the label and blank that tag.

### Why the previous attempts failed

Two independent landmines, both still present:

1. **CRD size vs client-side apply.** The `applications` CRD is 275 KB in 7.3.6 and grows on every hop. ArgoCD applies client-side, writing the manifest into `kubectl.kubernetes.io/last-applied-configuration`, which has a hard 262,144-byte limit. Live annotations are already at 130 KB (`applications`) and 222 KB (`applicationsets`). Chart `9.4.12` was the first to ship `crds.annotations: {argocd.argoproj.io/sync-options: ServerSideApply=true}` — charts `7.9.1` and `8.6.4` do **not** have it.
2. **Stale `redis-secret-init` Helm hooks.** The ServiceAccount, Role, RoleBinding and completed Job have existed for 566 days. argo-helm issue [#3756](https://github.com/argoproj/argo-helm/issues/3756) (open, reproduced on chart 9.4.4) is exactly this: PreSync Role/RoleBinding fail `already exists` → `SyncFailed`.

Server-side apply resolves both, because apply adopts existing objects instead of creating them. Both problems exist **because ArgoCD manages itself**: a plain `helm upgrade` would not write `last-applied` and would run the hooks natively.

### Self-management hazards

1. **No self-repair.** If a hop breaks the controller or repo-server, ArgoCD cannot sync the `git revert`. `helm rollback` is unavailable (see Rollback). The fallback is rendering `charts/argo-cd` locally and applying it with server-side apply, rehearsed in Phase 0.
2. **Cascade-delete exposure.** The `argo-cd` Application carries `resources-finalizer.argocd.argoproj.io`, and `root-app` prunes. If the `argo-cd` Application ever drops out of root-app's render (`argocd.enabled: false`, a template error, a rename), root-app prunes it and the finalizer deletes every ArgoCD workload. Since Argo CD 2.7, `helm.sh/resource-policy: keep` behaves like `Delete=false` on Application deletion ([argo-cd#13157](https://github.com/argoproj/argo-cd/pull/13157)), so the CRDs *should* survive, but the controller, server, repo-server and redis would not. Prune handling of that annotation has an open bug ([argo-cd#17819](https://github.com/argoproj/argo-cd/issues/17819)), so do not rely on it.

### Child-app render impact (verified 2026-12-03)

All 18 enabled external child charts were rendered with their pinned versions and inline values under Helm `3.14.4` (bundled with v2.11), `3.19.2` (≈ v3.3/v3.4) and `4.2.0` (v3.5+), then diffed:

| Helm | Result |
|---|---|
| 3.19.2 | **Zero** real manifest changes in any app. airflow's `ttlSecondsAfterFinished: null` (`charts/root-app/templates/airflow.yaml:55`, `:68`) renders identically, so the Helm 3.17 null-handling concern is resolved. |
| 4.2.0 | Whitespace-only for most apps. Real changes: coder drops `readOnlyRootFilesystem: null`; datahub-prerequisites adds `seLinuxOptions: null`; zitadel's ConfigMap drops 3 null keys (`MachineKeyPath`, `Skip`, `PatPath`), changing `checksum/configmap`, so **zitadel pods roll once**. Functionally inert. |

Expected noise in every render diff: datahub, datahub-prerequisites and zitadel generate random secrets/certs (`randAlphaNum`/`genCA`) on each render. This is pre-existing and unrelated to the upgrade. Do not treat it as a regression.

The only OCI chart source in use is trueforge (`tfy.jfrog.io`, HTTPS), so Helm 4's plain-HTTP OCI change does not apply. ghost (`registry-1.docker.io`) is disabled. No Application sets `spec.source.helm.version`.

Not covered by that test: the `charts/argo-cd` wrapper itself (rendered per phase below), and ArgoCD's exact render flags (`--api-versions` from the live cluster).

## Architecture Decisions

1. **ServerSideApply is configured before any version bump** (Phase 0), not later. Required for the 7.9.1 and 8.6.4 hops, which have no chart-native SSA annotation. **Revised during Phase 0:** on Argo CD 2.x, app-level `ServerSideApply=true` switches diffing to structured-merge diff with the embedded k8s schema, which predates k8s 1.33 and fails on live Deployments (`.status.terminatingReplicas: field not declared in schema`, [argo-cd#25767](https://github.com/argoproj/argo-cd/issues/25767)). So Phases 0–2 use **per-resource SSA on the 3 CRDs only** (via `crds.annotations`), which fixes the CRD-size landmine but not the hook landmine. App-level SSA is re-added at the start of Phase 3, once on v3.1.8.
2. **Target the latest release, v3.6.4 (chart 10.20.4).** The Helm 4 blast radius that previously justified stopping at v3.4 was measured as negligible (see Child-app render impact). Stopping at 3.4 would leave the install stuck on v3.4.4–v3.4.6 while upstream ships 3.4.16.
3. **One Argo CD minor line per hop from P3 onward** (3.4 → 3.5 → 3.6), so the Helm 4 switch (P4) is isolated from the 3.6 changes (P5).
4. **Resource tracking stays pinned to `label` through every version hop**, then migrates in Phase 6. v3.0 flips the default to `annotation`; pinning keeps version upgrades and the tracking migration from ever being in flight together.
5. **Migrate to `annotation+label`, not pure `annotation`.** It tracks by the `argocd.argoproj.io/tracking-id` annotation but keeps writing the instance label for information only ([resource tracking docs](https://argo-cd.readthedocs.io/en/stable/user-guide/resource_tracking/)), which preserves alloy's `argocd.application.name` tagging with no alloy change.
6. **Auto-sync is disabled on the `argo-cd` Application for Phases 0–5** and restored in Phase 6. All other Applications keep auto-sync throughout.
7. **Remove `resources-finalizer.argocd.argoproj.io` from the `argo-cd` Application only** (Phase 0). Deleting the self-managing app should orphan ArgoCD, not uninstall it. All other Applications keep the finalizer per the repo convention.
8. **Accept Argo CD v3.0's new defaults**: default `resource.exclusions`, `resource.customizations.ignoreResourceUpdates`, `ignoreResourceStatusField: all`, and `controller.resource.health.persist: false`.
9. **Version control strategy: checkpoint commits on `main`.** ArgoCD deploys from `targetRevision: HEAD`, so each phase is one commit and rollback is `git revert` plus a manual sync. Do not batch phases into one commit.

## Assumptions

- The `private-apps` SSH deploy key for `git@github.com:singh-gur/private_charts.git` is regenerable by the user, so losing that Secret is recoverable rather than fatal. It is a credentialed SSH repo, so the v3.5 `known_hosts` change (which affects only SSH repos *without* credentials) does not apply.
- `.backups/` is gitignored, so anything written there will not be committed.
- The repo's `values_local.yaml` override mechanism is not in play for `charts/argo-cd/`.
- No Service named `argo-cd-argocd-application-controller` was created by hand (chart 10.13.0 creates a headless Service with that name). Checked in Phase 5.

## Constraint: Secret handling

The executing agent must **not** read, dump, decode, or inspect Kubernetes Secrets. Every step in this plan touching Secret contents is marked *(user-performed)*. Note that `just backup-argocd` writes full Secret data into `.backups/` — running it is the user's decision.

## Phase Strategy

Phase 0 carries all the risk reduction and ends by syncing at the **current** chart version, proving CRD server-side apply works before anything moves. Phases 1–5 are then mechanically similar single-version hops, each independently revertable. Phase 6 is the one deliberate behavior migration and the return to auto-sync.

### Standard hop procedure (Phases 1–5)

1. Bump the **dependency** version only in `charts/argo-cd/Chart.yaml` (leave the parent chart `version: 1.0.0` alone), then `helm dependency update charts/argo-cd`.
2. Render with the Helm version the *target* ArgoCD bundles, and diff against the previous phase's render. Confirm the diff is limited to the changes the phase expects.
3. Commit, push, manually sync the `argo-cd` Application, and watch to completion.
4. Run `kubectl get applications -A` and confirm all 21 are Synced/Healthy, with no unexpected pruning.

---

## Phase 0 — Backup & Pre-flight Hardening

- **Objective**: Establish a restore point, remove the self-management hazards, and reconfigure ArgoCD so that CRD apply and Helm hooks cannot fail, verified by a clean sync at the unchanged chart version.
- **Status**: Complete
- **Complexity**: Medium
- **Estimated Time**: 75–105 min
- **Prerequisites**: None

### Context for this Phase

No version changes here. The final gate is a manual sync at `7.3.6` that must succeed with server-side apply active. If that sync fails, the version hops will fail too, and this is the cheapest possible place to discover it.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `justfile` | modify | Fix recipes that target the wrong namespace and the broken `sed` |
| `charts/root-app/templates/argo-cd.yaml` | modify | Remove the resources finalizer (app-level `ServerSideApply=true` was added, then removed; see Architecture Decision 1) |
| `charts/root-app/values.yaml` | modify | Set `argocd.syncPolicy.automated: false` |
| `charts/argo-cd/values.yaml` | modify | Pin tracking/params/networkPolicy, add CRD SSA annotation and CRD ignoreDifferences, remove dead key |
| `AGENTS.md` | modify | Document the finalizer exception for the self-managing `argo-cd` Application |

### Implementation Tasks

- [x] **Backup** *(user-performed)*: on a control-plane node, run `sudo k3s etcd-snapshot save --name pre-argocd-upgrade`, then confirm with `sudo k3s etcd-snapshot ls`. Snapshots default to `/var/lib/rancher/k3s/server/db/snapshots/`. Copy the snapshot off-node before proceeding.
- [x] `justfile` — fix `backup-argocd` and `validate-argocd`: they query `-n argocd`, but this install is in `default`, so they have silently produced empty backups. Make the namespace a recipe variable defaulting to `default`.
- [x] `justfile` — fix `upgrade-argocd`/`rollback-argocd`: `sed -i 's/version: .*/version: {{version}}/'` rewrites **both** `version:` lines in `Chart.yaml`, clobbering the parent chart version. Target only the dependency version. Also fix `CURRENT_VERSION`, which greps `apiVersion: v2` first and reports `v2`.
- [x] `justfile` — fix `list-argocd-versions`: uses repo name `argo-cd/argo-cd`; the configured repo is `argo`, so the correct search is `argo/argo-cd`.
- [x] Run `just backup-argocd` *(user decides; writes Secret data to `.backups/`)*.
- [x] ~~`charts/root-app/templates/argo-cd.yaml` — add `- ServerSideApply=true` to both `syncOptions` lists~~ Added, then removed in `f228483`: it caused a ComparisonError on 2.x (see Architecture Decision 1). Deferred to Phase 3.
- [x] `charts/root-app/templates/argo-cd.yaml` — remove the `finalizers:` block (`resources-finalizer.argocd.argoproj.io`). Leave the finalizer on every other Application, including `root-app`.
- [x] `AGENTS.md` — under "ArgoCD Application CRD Standards" → required fields, note that the self-managing `argo-cd` Application intentionally omits the resources finalizer, and why.
- [x] `charts/root-app/values.yaml` — set `argocd.syncPolicy.automated: false` to stop auto-sync on the ArgoCD app for the duration.
- [x] `charts/argo-cd/values.yaml` — apply all of the following under the `argo-cd:` key:
  - Remove `applicationSet.enabled: false`. This key exists in **no** chart version 7.x–10.x; the controller is deployed regardless and the line is misleading. No ApplicationSets exist, so the idle controller is harmless.
  - Add `crds.annotations."argocd.argoproj.io/sync-options": ServerSideApply=true`.
  - Add `configs.cm."application.resourceTrackingMethod": label` to pin v2 tracking behavior across the v3.0 boundary.
  - Add `configs.cm."resource.customizations.ignoreDifferences.apiextensions.k8s.io_CustomResourceDefinition"` with `jsonPointers: [/spec/preserveUnknownFields]`, since v3.0 stops auto-ignoring that field and other charts' CRDs (alloy ships one) would drift OutOfSync.
  - Add `configs.params."applicationsetcontroller.policy": sync` to preserve current behavior past chart 9.0.0, which drops the chart default.
  - Add `global.networkPolicy.create: false` to preserve current behavior past chart 10.0.0, which flips the default to `true`.
- [x] `helm dependency update charts/argo-cd && helm lint charts/argo-cd`, then render and diff against live to confirm the only changes are the intended ConfigMap keys and CRD annotations — no image or workload changes.
- [x] **Rehearse the manual fallback** (no cluster changes; server-side dry run only):
  ```bash
  helm template argo-cd charts/argo-cd -n default --include-crds \
    | kubectl apply -n default --server-side --force-conflicts \
        --field-manager=argocd-controller --dry-run=server -f -
  ```
  It must complete without errors. Record the exact command next to the backup so it is ready if ArgoCD cannot sync itself.
- [x] Commit and push in two commits, so the `argo-cd` app cannot auto-sync the new values before root-app turns its auto-sync off: `afb7f75` (root-app, justfile, docs) then `c7c41f1` (`charts/argo-cd/values.yaml`), plus fix `f228483`. Confirmed root-app applied the finalizer removal and `automated` off, and the `argo-cd` app compares cleanly (OutOfSync on exactly the 3 CRDs, `argocd-cm` and 3 workloads).
- [x] *(user-performed)* Manually sync the `argo-cd` Application in the UI and watch it to completion.

### Verification

- [x] `sudo k3s etcd-snapshot ls` lists `pre-argocd-upgrade`, and a copy exists off-node
- [x] `kubectl get applications.argoproj.io argo-cd -n default -o jsonpath='{.metadata.finalizers}'` is empty
- [x] `kubectl get applications.argoproj.io argo-cd -n default -o jsonpath='{.spec.syncPolicy.automated}'` is empty
- [x] `kubectl get crd applications.argoproj.io -o yaml` shows an `argocd.argoproj.io` entry under `metadata.managedFields` with `manager: argocd-controller` and `operation: Apply`
- [x] No `already exists` errors on `redis-secret-init` resources in the sync result
- [x] `kubectl get cm argocd-cm -n default -o jsonpath='{.data.application\.resourceTrackingMethod}'` returns `label`
- [x] The fallback dry run completed cleanly
- [x] `kubectl get applications -A` — all 21 Synced/Healthy
- [x] ArgoCD server image still `v2.11.4` (nothing should have upgraded)

### Completion Gate

**Result (2026-12-04): passed.** Sync `f228483` Succeeded; the 3 CRDs were `serverside-applied` (manager `argocd-controller`/Apply); the `redis-secret-init` hooks were recreated without `already exists` errors; tracking is `label`; still v2.11.4; all 21 apps Synced/Healthy; no ArgoCD NetworkPolicies.

User confirms the sync succeeded with the CRDs applied server-side, no hook collisions, and that the finalizer is gone. **If this gate fails, do not proceed** — the version hops depend on it.

### Outputs

- Verified etcd snapshot and rehearsed manual fallback
- ArgoCD syncing its own chart via server-side apply
- Self-managing Application no longer cascade-deletes ArgoCD
- Tracking, params, and networkPolicy pinned; dead config removed
- Working `justfile` backup/validate/upgrade recipes

---

## Phase 1 — Chart 7.9.1 (Argo CD v2.14.11)

- **Objective**: Reach the last v2.x chart, proving the hop mechanics before the major.
- **Status**: Complete
- **Complexity**: Low
- **Estimated Time**: 30 min
- **Prerequisites**: Phase 0 complete

### Context for this Phase

Crosses Argo CD v2.12, v2.13, v2.14. Low risk here: the v2.12 cluster-secret `project` scoping change needs no action (no cluster secrets carry a `project`), and the v2.13/v2.14 changes concern Dex and CronJob job naming. Never target `v2.14.0`, which shipped a broken image reference; chart `7.9.1` is `v2.14.11`.

Chart 7.9.0's redis-ha advisory does not apply — this install uses the single `argocd-redis` Deployment.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/argo-cd/Chart.yaml` | modify | Dependency version `7.3.6` → `7.9.1` |
| `charts/argo-cd/Chart.lock` | modify | Regenerated by `helm dependency update` |

### Implementation Tasks

- [x] Follow the standard hop procedure to `7.9.1`; confirm the render diff is limited to image tags, chart labels, and expected CRD growth
- [x] Watch the control plane restart: the application-controller StatefulSet and server Deployment roll during this sync

### Verification

- [x] `kubectl get deploy argo-cd-argocd-server -n default -o jsonpath='{.spec.template.spec.containers[0].image}'` returns `v2.14.11`
- [x] All 5 ArgoCD workloads Running and Ready
- [x] `kubectl get applications -A` — all 21 Synced/Healthy
- [x] UI reachable at `https://argocd.gsingh.io` and login works

### Completion Gate

**Result (2026-12-04): passed.** Sync `28253b8` Succeeded; all 5 workloads on v2.14.11 (redis 7.2.8-alpine) and Ready; CRDs `serverside-applied` (`applications` now ~299 KB rendered); `redis-secret-init` hooks recreated cleanly; tracking `label`; all 21 apps recompared under v2.14 with no conditions and Synced/Healthy; UI returns 200.

User confirms ArgoCD is on v2.14.11 and all applications are healthy.

### Outputs

- Chart 7.9.1 deployed; hop procedure validated

---

## Phase 2 — Chart 8.6.4 (Argo CD v3.1.8) — the major

- **Objective**: Cross the v2 → v3 major boundary with tracking behavior unchanged.
- **Status**: Complete
- **Complexity**: Medium
- **Estimated Time**: 45–60 min
- **Prerequisites**: Phase 1 complete

### Context for this Phase

The v2.14 → v3.0 upgrade is documented as low-risk, and most of its breaking changes are already neutralized: tracking is pinned to `label` (Phase 0), CRD `preserveUnknownFields` diffs are ignored (Phase 0), and Dex/ApplicationSet/legacy-repo changes do not apply to this install.

Remaining items:

- **Logs RBAC** becomes enforced by default and `server.rbac.log.enforce.enable` is removed. This install technically matches the "affected" profile (empty `policy.default`, flag set to `false`), but with `admin.enabled: true` and no OIDC, the admin user bypasses RBAC and nothing breaks in practice.
- **Bundled Helm moves to 3.17.x**, which changed `null` handling. Verified a no-op for every enabled app, including airflow (see Child-app render impact). No action needed.
- **Metrics removed**: `argocd_app_sync_status`, `argocd_app_health_status`, `argocd_app_created_time`. No dashboard or alert in this repo references them. If one exists outside the repo, move it to `argocd_app_info`.

v3.0's accepted new defaults mean `.status.resources[].health` disappears from Application CRs (`resourceHealthSource: appTree`). `just backup-all-apps` dumps will no longer carry per-resource health — expected, not a regression to fix.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/argo-cd/Chart.yaml` | modify | Dependency version `7.9.1` → `8.6.4` |
| `charts/argo-cd/Chart.lock` | modify | Regenerated |

### Implementation Tasks

- [x] Follow the standard hop procedure to `8.6.4`; confirm the CRD SSA annotation from Phase 0 is still present on all 3 CRDs (chart 8.x has no native default)
- [x] Confirm `argocd-cm` no longer carries `server.rbac.log.enforce.enable`; if the chart still emits it, drop it from values

### Verification

- [x] Server image reports `v3.1.8`
- [x] `kubectl get cm argocd-cm -n default -o jsonpath='{.data.application\.resourceTrackingMethod}'` still returns `label`
- [x] Resources still carry the `argocd.argoproj.io/instance` label; no `tracking-id` annotations have appeared
- [x] `kubectl get applications -A` — all 21 Synced/Healthy, **no unexpected pruning**
- [x] Airflow app Synced/Healthy and its scheduled jobs unaffected
- [x] UI reachable and login works

### Completion Gate

**Result (2026-12-04): passed.** Sync `90d4bf6` Succeeded; all workloads on v3.1.8 (redis 7.2.11-alpine) and Ready; CRDs `serverside-applied` with the SSA annotation; `redis-secret-init` hooks recreated cleanly; `server.rbac.log.enforce.enable` dropped via a `null` override; tracking `label` with 0 `tracking-id` annotations; all 21 apps recompared under v3.1.8 with no conditions, Synced/Healthy, per-app resource counts unchanged (no pruning); airflow untouched; UI login works. v3.0 default `resource.exclusions` cover Endpoints/EndpointSlice/Lease, which no app manages directly.

User confirms ArgoCD is on v3.1.8, tracking is still label-based, and no resources were pruned.

### Outputs

- Chart 8.6.4 deployed; v2 → v3 major crossed with tracking untouched

---

## Phase 3 — Chart 9.7.1 (Argo CD v3.4.4)

- **Objective**: Cross v3.2–v3.4 on the last Helm 3 release line.
- **Status**: Complete
- **Complexity**: Medium
- **Estimated Time**: 45–60 min
- **Prerequisites**: Phase 2 complete

### Context for this Phase

Crosses Argo CD v3.2, v3.3, v3.4. Chart 9.7.1 is `>= 9.4.12`, so the SSA annotation is now chart-native and the Phase 0 pin becomes redundant but harmless — keep it, since removing it would be a behavior change for no gain.

Expected non-failures:

- **v3.2 adds CronJob health checks.** The only CronJobs are Rancher/fleet-managed (`fleet-cleanup-gitrepo-jobs`, `rke2-machineconfig-cleanup-cronjob`), so the `rancher` app may display `Degraded` based on last-job health. Cosmetic; does not trigger deletion.
- **v3.3 ApplicationSet CRD size**: already handled by SSA from Phase 0.
- **v3.4 changes `Missing` health** to apply only when *all* an app's resources are missing.
- **v3.4 changes stored cluster version format** to `vMajor.Minor.Patch`. No cluster generators exist.
- Chart 9.0.0 drops chart defaults under `configs.params`; `applicationsetcontroller.policy` and `server.insecure` are explicitly pinned so this is a no-op.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/root-app/templates/argo-cd.yaml` | modify | Re-add app-level `ServerSideApply=true` (separate commit, before the bump) |
| `charts/argo-cd/Chart.yaml` | modify | Dependency version `8.6.4` → `9.7.1` |
| `charts/argo-cd/Chart.lock` | modify | Regenerated |

### Implementation Tasks

- [x] **Before bumping:** re-add `- ServerSideApply=true` to both `syncOptions` lists in `charts/root-app/templates/argo-cd.yaml` (and remove the 2.x comment there). Commit, push, let root-app sync, hard-refresh `argo-cd`, and confirm it reports **Synced with no ComparisonError**. Chart 9.x is where argo-helm#3756 hook collisions were reproduced, so app-level SSA matters from here. If the ComparisonError comes back on v3.1.8, revert that commit and rely on the hook contingency in Risks.
- [x] Follow the standard hop procedure to `9.7.1`; confirm `configs.params` still contains `server.insecure: true` and `applicationsetcontroller.policy: sync` after the 9.0.0 default removal
- [x] Review any app that flips to `Degraded` and confirm it traces to the v3.2 CronJob health check rather than a real fault

### Verification

- [x] Server image reports `v3.4.4`
- [x] `kubectl get cm argocd-cmd-params-cm -n default -o jsonpath='{.data.server\.insecure}'` returns `true`
- [x] Ingress still serves `argocd.gsingh.io` over Traefik; UI login works
- [x] `kubectl get applications -A` — all 21 Synced, Healthy except any explained-and-accepted CronJob `Degraded`
- [x] Tracking still `label`

### Completion Gate

**Result (2026-12-04): passed.** App-level SSA re-added in `8291d22` and compared cleanly on v3.1.8. Sync `76a9671` Succeeded; all workloads on v3.4.4 (redis 8.2.3-alpine) and Ready; hooks recreated cleanly; `server.insecure`/`applicationsetcontroller.policy` retained after the 9.0.0 params-default removal; the Phase 2 `server.rbac.log.enforce.enable: null` override was removed because chart 9.x rendered it as literal `<nil>`; tracking `label`; all 21 apps Synced/Healthy with no conditions and unchanged resource counts; no CronJob `Degraded` (no app tracks the Fleet CronJobs); ingress and UI OK.

User confirms ArgoCD is on v3.4.4 and any `Degraded` status is understood and accepted.

### Outputs

- Chart 9.7.1 / Argo CD v3.4.4 deployed

---

## Phase 4 — Chart 10.11.7 (Argo CD v3.5.7) — Helm 4

- **Objective**: Switch ArgoCD's bundled Helm to v4 as the only significant variable.
- **Status**: Complete
- **Complexity**: Medium
- **Estimated Time**: 45–60 min
- **Prerequisites**: Phase 3 complete

### Context for this Phase

v3.5 replaces bundled Helm with `4.2.0`, re-rendering every child chart. The pre-measured impact is negligible (see Child-app render impact): expect zitadel pods to roll once and nothing else of substance.

Other v3.5 changes, all checked against this install:

- Plain-HTTP OCI registries need `insecureOCIForceHttp` — none in use (trueforge is HTTPS).
- UI per-app CSS class prefixed with `user-app-`; UI extensions must be rebuilt for React 19 — no custom styles or extensions.
- Event-listing gRPC response type changed — no custom gRPC/REST clients.
- SSH `known_hosts` now enforced for SSH repos without credentials — `private_charts.git` has credentials; the other sources are HTTPS.
- GnuPG replaced by Source Integrity; impersonation extended — neither is configured.

Chart changes crossed: 10.0.0 flips `global.networkPolicy.create` to `true`, which is pinned `false` in Phase 0. Charts 10.13.0, 10.17.0 and 10.20.0 are not crossed until Phase 5.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/argo-cd/Chart.yaml` | modify | Dependency version `9.7.1` → `10.11.7` |
| `charts/argo-cd/Chart.lock` | modify | Regenerated |

### Implementation Tasks

- [x] Follow the standard hop procedure to `10.11.7`. Render the `charts/argo-cd` wrapper with **Helm 4.2.0** (download the release binary to a temp dir; do not replace the system `helm`) and confirm no NetworkPolicy objects appear in the output
- [x] Re-run the child-app render comparison (Helm 3.19.x vs 4.2.0) for every enabled app, since child chart versions may have moved since 2026-12-03. Method: render the root-app Applications, then for each external `chart:` source `helm pull` the pinned version and `helm template` it with the inline `helm.values` under both binaries, and diff. Ignore whitespace and the known random-secret apps. Anything beyond the known zitadel/coder/datahub-prerequisites null-field changes needs review before syncing
- [x] After the sync, refresh every Application (`argocd app get <app> --hard-refresh` or UI "Hard Refresh") so manifests are regenerated under Helm 4, then review any app that turns OutOfSync before letting auto-sync act on it

### Verification

- [x] Server image reports `v3.5.7`
- [x] `kubectl get networkpolicy -n default` shows no ArgoCD NetworkPolicies
- [x] `kubectl get applications -A` — all 21 Synced/Healthy after hard refresh
- [x] zitadel rolled once and is Healthy; login via zitadel still works (user-confirmed)
- [x] UI reachable and login works; tracking still `label`

### Completion Gate

**Result (2026-12-04): passed, except the zitadel login check, which is pending.** The 10.11.7 wrapper renders identically under Helm 3 and Helm 4 (whitespace only) with no NetworkPolicy. The child-app comparison (Helm 3.19.2 vs 4.2.0, 18 external apps plus root-app) found only the known coder/datahub-prerequisites/zitadel null-field changes and the random-value noise; zitadel's `alpine/k8s` tag is KubeVersion-derived and already 1.36.0 live. Sync `2ab006a` Succeeded; all workloads on v3.5.7 (redis 8.6.4-alpine); all 21 apps hard-refreshed under Helm 4 with no conditions and unchanged resource counts. New in v3.5: post-delete finalizers on the zitadel Application put root-app into an OutOfSync self-heal loop (harmless churn), to be fixed by the root-app SSA follow-up in Phase 5. Auto-syncs after the cache flush regenerated random secrets in zitadel/datahub/datahub-prerequisites (see Risks); Kafka restarted cleanly.

User confirms ArgoCD is on v3.5.7 and every child app reconciled cleanly under Helm 4.

### Outputs

- Chart 10.11.7 / Argo CD v3.5.7 deployed; Helm 4 rendering in place

---

## Phase 5 — Chart 10.20.4 (Argo CD v3.6.4)

- **Objective**: Reach the latest release.
- **Status**: Complete
- **Complexity**: Low
- **Estimated Time**: 30–45 min
- **Prerequisites**: Phase 4 complete

### Context for this Phase

v3.6 changes, checked against this install:

- OpenTelemetry env var rename and TLS/sampler changes — no OTLP configured.
- **Applications with `ServerSideApply=true` now use Server-Side Diff.** This applies to the `argo-cd` Application (app-level SSA from Phase 3) and fission (disabled). Expect a little more kube-apiserver load from dry-run requests, and validating webhooks now surface errors at diff time. No action needed.
- `argocd app diff --local --server-side-generate` default includes now add `*.tpl` and `Chart.lock` — only affects manual CLI diffs.

Chart changes crossed:

- **10.13.0** creates a headless Service named after the controller StatefulSet (`argo-cd-argocd-application-controller`). A hand-made Service with that name would block the upgrade.
- **10.17.0** drops `helm.sh/chart` from pod templates, so **every ArgoCD pod rolls once**. Nothing in this repo selects pods on that label.
- **10.20.0** stops automounting the service account token in repo-server and redis pods. No CMP sidecars, vault plugin or extra redis containers exist, so nothing needs it.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/argo-cd/Chart.yaml` | modify | Dependency version `10.11.7` → `10.20.4` |
| `charts/root-app/templates/root-app.yaml` | modify | Follow-up: add `ServerSideApply=true` to root-app (separate commit, after the hop) |
| `charts/argo-cd/Chart.lock` | modify | Regenerated |

### Implementation Tasks

- [x] Before bumping: `kubectl get svc -n default argo-cd-argocd-application-controller` must return NotFound. If it exists and was not created by the chart, delete it per the chart 10.13.0 note
- [x] Follow the standard hop procedure to `10.20.4`
- [x] Watch all ArgoCD pods roll once (chart 10.17.0)
- [x] **Follow-up (separate commit, after the hop is verified): root-app server-side apply.** Since v3.5, Argo CD adds `post-delete-finalizer.argocd.argoproj.io` and `.../cleanup` (owned by manager `argocd-application-controller`) to child Applications whose charts have Helm `post-delete` hooks (zitadel's `cleanupJob`). root-app applies client-side, which replaces the whole `finalizers` list on custom resources: root-app stays OutOfSync on `Application/zitadel`, and every self-heal or sync strips the post-delete finalizers until the controller re-adds them. `finalizers` is a `listType: set`, so with SSA root-app owns only the entries it declares. A server dry run (`kubectl apply --server-side --field-manager=argocd-controller --dry-run=server`) of the zitadel Application keeps all three finalizers, while the client-side dry run keeps only `resources-finalizer`. Steps:
  - Add a `syncPolicy.syncOptions: [ServerSideApply=true]` list to `charts/root-app/templates/root-app.yaml`. On v3.6, SSA apps diff via Server-Side Diff automatically, and client-side-apply migration (on by default) moves field ownership to the SSA manager.
  - Commit, push, and let root-app self-sync (it manages itself).
  - Verify: root-app Synced with no conditions; `kubectl get applications.argoproj.io zitadel -n default -o jsonpath='{.metadata.finalizers}'` keeps all three entries across a further root-app sync; no child app starts a new sync (each child's `operationState.startedAt` is unchanged); child Applications' `managedFields` show `argocd-controller` / `Apply`.
  - Rollback: revert the commit. Client-side apply resumes, and the finalizer churn returns but is harmless.

### Verification

- [x] Server image reports `v3.6.4`
- [x] All ArgoCD workloads Running and Ready, and repo-server can still render (pick any app → Hard Refresh succeeds)
- [x] `kubectl get applications -A` — all 21 Synced/Healthy (root-app only after the SSA follow-up)
- [x] UI reachable and login works; tracking still `label`
- [x] Follow-up verified: root-app Synced on SSA, zitadel keeps its post-delete finalizers, no child app re-synced

### Completion Gate

**Result (2026-12-04): passed.** Sync `4f4ee61` Succeeded; all workloads on v3.6.4 and Ready; the new headless controller Service was created; repo-server and redis run with `automountServiceAccountToken: false`, and repo-server still renders (all 21 apps hard-refreshed with no conditions); the only resource-count change is argo-cd 40 -> 41 (the new Service); tracking `label`; UI OK. Root-app SSA follow-up `9bd60d6`: root-app is Synced, zitadel keeps all three finalizers, and no child app re-synced. The first SSA sync (21:24:41) still stripped the post-delete finalizers once, likely the loop's last self-heal racing the option change; the controller re-added them about 2 minutes later and they have stayed.

User confirms ArgoCD is on v3.6.4 and all applications are healthy.

### Outputs

- Chart 10.20.4 / Argo CD v3.6.4 deployed; version upgrade complete

---

## Phase 6 — Tracking Migration & Restore Auto-Sync

- **Objective**: Migrate from label-based to `annotation+label` tracking as the only variable in play, then restore normal automation.
- **Status**: Complete
- **Complexity**: Medium
- **Estimated Time**: 45 min
- **Prerequisites**: Phase 5 complete and stable for at least one reconciliation cycle

### Context for this Phase

Annotation-based tracking has been the Argo CD default since v3.0 and is more reliable than labels, which external tooling can copy between resources. `annotation+label` tracks by the annotation but still writes the instance label for information only, which keeps alloy's `argocd.application.name` tag working (`charts/root-app/templates/alloy.yaml:111-133`).

The documented edge case: if the **first sync after the switch** includes a resource deletion, ArgoCD will not recognize the resource as managed and will **fail to delete it**, leaving an orphan. The failure mode leaves things behind rather than removing them, so the 17 apps with `prune: true` are not a mass-deletion hazard. The remedy is to explicitly sync every application right after the flip, even ones already showing Synced, so orphan detection is correct on subsequent syncs.

No app uses `ApplyOutOfSyncOnly=true`, which is the condition requiring special handling.

### Files

| Path | Action | Purpose |
| --- | --- | --- |
| `charts/argo-cd/values.yaml` | modify | `application.resourceTrackingMethod` → `annotation+label` |
| `charts/root-app/values.yaml` | modify | Restore `argocd.syncPolicy.automated: true` |

### Implementation Tasks

- [x] Change `configs.cm."application.resourceTrackingMethod"` from `label` to `annotation+label`. Keep the key explicit rather than deleting it, so the setting stays visible in git.
- [x] Commit, push, manually sync the `argo-cd` Application, confirm the controller restarts cleanly
- [x] Explicitly sync **all 21 applications**, including ones reporting Synced
- [x] Spot-check several resources across different apps for the `argocd.argoproj.io/tracking-id` annotation in the format `<app>:<group>/<kind>:<namespace>/<name>`, **and** confirm the `argocd.argoproj.io/instance` label is still present. The docs describe the informational label as `app.kubernetes.io/instance`; this install sets `application.instanceLabelKey: argocd.argoproj.io/instance`, so verify which key is actually written. If it is not `argocd.argoproj.io/instance`, update the alloy rules to read the key that is
- [x] Confirm in Grafana/OpenObserve that telemetry still carries `argocd.application.name`
- [x] Restore `argocd.syncPolicy.automated: true` in `charts/root-app/values.yaml`, commit, push, and sync once manually so auto-sync resumes from a known-good state
- [x] Check for orphaned resources left with no owning app
- [x] *(user-performed)* Delete `.backups/argocd/` — it holds ArgoCD Secret data from `just backup-argocd` and is no longer needed once the upgrade is stable

### Verification

- [x] `kubectl get cm argocd-cm -n default -o jsonpath='{.data.application\.resourceTrackingMethod}'` returns `annotation+label`
- [x] Sampled resources carry `argocd.argoproj.io/tracking-id` and the instance label alloy reads
- [x] `argocd.application.name` still populated in telemetry
- [x] `kubectl get applications -A` — all Synced/Healthy
- [x] `kubectl get applications.argoproj.io argo-cd -n default -o jsonpath='{.spec.syncPolicy.automated}'` is populated
- [x] A trivial test change reconciles automatically, confirming auto-sync is live (prefect + prefect-worker bump `1f7440f`: root-app auto-synced, then both apps auto-synced to Prefect 3.9.6 within ~4 min of the push; zitadel kept its post-delete finalizers through the first real root-app SSA sync)

### Completion Gate

**Result (2026-12-04): passed.** Tracking switched in `f12792f`; the user synced `argo-cd`, then all 21 apps without prune. Every managed Deployment/StatefulSet/DaemonSet/Service/ConfigMap carries both `argocd.argoproj.io/tracking-id` and the `argocd.argoproj.io/instance` label (the configured `instanceLabelKey` is what gets written, not `app.kubernetes.io/instance`), so alloy needed no change. OpenObserve confirms `argocd_application_name` is populated; untagged logs come only from non-ArgoCD workloads (longhorn, kube-system, cattle-*). No pruning. The only count change is airflow 30 -> 29: the pre-existing leftover Secret `airflow-redis-password` (an old pre-install hook, unreferenced) is no longer counted as managed. Another pre-existing orphan: the failed `zitadel-cleanup` post-delete Job (2026-03-21). Auto-sync restored in `f74cf01`; argo-cd stays Synced with no pruning. Pending user items: delete `.backups/argocd/`, zitadel login check (Phase 4), and the two pre-existing orphans.
**Cleanup (2026-12-04):** `.backups/argocd/` deleted by the user, and zitadel login confirmed. The two pre-existing orphans were deleted after confirming nothing references them: `airflow/airflow-redis-password` (unreferenced; redis uses `airflow-redis-credentials`) and `default/zitadel-cleanup` (failed chart-9.17.1 post-delete hook Job that Argo CD flagged `requiresPruning`). zitadel and airflow stay Synced/Healthy.


User confirms annotation tracking is active, alloy tagging still works, no orphans were introduced, and auto-sync is restored.

### Outputs

- `annotation+label` tracking active
- Auto-sync restored on the ArgoCD Application
- Upgrade complete: chart 10.20.4 / Argo CD v3.6.4

---

## Phase Dependencies

Strictly sequential — `Phase 0 → 1 → 2 → 3 → 4 → 5 → 6`. No phase may run in parallel with another, since every phase mutates the same control plane. Phase 0's gate is load-bearing for all later phases.

## Rollback

Per phase: `git revert` the phase commit, push, manually sync. Because auto-sync is off for Phases 0–5, a failed sync leaves the previous state running rather than cascading.

If ArgoCD is too broken to sync its own revert, use the fallback rehearsed in Phase 0 from the reverted commit, this time without `--dry-run`:

```bash
helm dependency build charts/argo-cd
helm template argo-cd charts/argo-cd -n default --include-crds \
  | kubectl apply -n default --server-side --force-conflicts --field-manager=argocd-controller -f -
```

Caveats:

- **CRD downgrade is the least-tested path.** CRDs are `resource-policy: keep`, and reverting a chart applies an older CRD schema over newer stored objects. Argo CD's v3 CRDs are supersets of v2's, so this is usually safe, but prefer fixing forward over reverting a CRD-bearing phase.
- If the control plane is unusable and neither a revert sync nor the manual fallback works, restore from the Phase 0 etcd snapshot.
- `helm rollback` is not available — the release is ArgoCD-managed, and the `sh.helm.release.v1.argo-cd.v1` secret is a stale artifact of the original install, not a live release history.

## Risks

- **Rollback across CRD versions** — mitigated by the etcd snapshot and a fix-forward preference.
- **ArgoCD cannot repair itself** — mitigated by the rehearsed manual fallback and the etcd snapshot.
- **Cascade deletion of ArgoCD via the self-managing Application** — mitigated by removing its finalizer in Phase 0 and never toggling `argocd.enabled` or renaming the app during the upgrade. `root-app` still carries its finalizer, so deleting `root-app` would still cascade to every child app. Out of scope here, but worth a separate decision.
- **Bundled Helm moves 3.15 → 3.19 → 4.2** across these hops, re-rendering all child charts. Measured impact is negligible; mitigated further by re-running the render comparison in Phase 4 and hard-refreshing every app after it.
- **17 apps with `prune: true`** could act on a half-upgraded control plane. Mitigated by auto-sync being off for the ArgoCD app and by syncing one phase at a time.
- **Stale `redis-secret-init` hooks** (argo-helm [#3756](https://github.com/argoproj/argo-helm/issues/3756)). Primary mitigation is app-level SSA adoption from Phase 3 (unavailable on 2.x; see Architecture Decision 1). For Phases 0–2, hooks apply client-side exactly as today's 7.3.6 syncs do, which succeed. Contingency: delete the stale `argo-cd-argocd-redis-secret-init` ServiceAccount, Role, RoleBinding and Job. **Never delete the `argocd-redis` Secret** — that rotates redis auth and requires restarting every component.
- **Alloy telemetry tagging** depends on the instance label — mitigated by `annotation+label` tracking and an explicit check in Phase 6.
- **`targetRevision: HEAD`** means the source is re-read on every reconciliation. Avoid pushing unrelated commits to `main` mid-phase.
- **Random secrets regenerate on every re-render (pre-existing, out of scope).** Each hop restarts the ArgoCD redis cache, so every chart is re-rendered and auto-sync applies newly generated `randAlphaNum`/`genCA` values: zitadel (`zitadel-login-service-key`, pods roll), datahub-prerequisites (Kafka KRaft cluster ID and user passwords, Kafka rolls; StatefulSet already at revision 270 before the upgrade), datahub (`datahub-gms-secret`, including its encryption key; GMS picks it up on its next restart, which may break decryption of secrets stored in datahub). Kafka restarted cleanly after Phase 4. Follow-up after the upgrade: pin these through out-of-band `existingSecret`s per AGENTS.md.

## Questions for User

None outstanding.
