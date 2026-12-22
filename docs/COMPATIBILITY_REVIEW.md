# Reviewing a Hive compatibility change

Use one private record per product and installation. Separate observations from proposed
changes. Keep credentials, identifiers, raw URLs, bodies, browser state and host details out
of public reviews. A product release, a signed pair, an installed receipt and a working user
journey answer different questions.

## Check the consumers

1. Identify the interface, owner, caller, current release, replacement version and rollback
   dependency. Include standalone operators, SDKs, jobs, downstream images, old controllers
   and dormant restore tools. Trace both direct ingress and routed requests.
2. Verify a successful read, a refused request and the replacement on a disposable installation.
   Check a known read increments the expected protected counter. Record the synthetic traffic
   separately. Never replay an upgrade, enrollment or other write to measure usage.
3. Record UTC interval, process restarts, deployment revisions, scrape gaps and uncovered
   entry points for each installation. Keep zero, unavailable and unobserved distinct.
   Check aggregate counts by operation, method and outcome. Never combine two layers into a
   single request count. A proxied request can appear at both layers.
4. Check whether the existing client can recover after an interrupted operation and whether
   rollback to the released client preserves its credentials and configuration. Keep the
   old interface while clients or recovery depend on it.

Where available, these Prometheus queries show estimates for the last day. Select the
installation and service in your monitoring system first. Adjust the Emberpath metric
prefix for the deployment. Inspect each process before summing. A counter series may
only appear after the first request, so a missing series or flat increase cannot prove
absence of use.

```promql
sum by (method, route, outcome) (
  increase(hivemem_ts_dashboard_requests_total[1d])
)
```

```promql
sum by (method, operation, status_class) (
  increase(hive_router_legacy_admin_requests_total[1d])
)
```

Verify the HiveMem series with an authorized GET of `/dashboard/api/memory-options`
and the Emberpath series with an authorized GET of `/api/hive/updates`. Compare the
two scrapes straddling the request. Include failures in the review. For obsolete APIs
and the npm 1.x coordinator, record the shipped replacement and notice date. Allow at
least 30 days after shipment and reserve breaking removals for a major release. Neither
a PR date nor a private candidate starts that interval.

## Reassess the installed services

After feature rollout, compare equal observation windows with the same sources and
coverage. Confirm direct and external consumers with their operators. Retain the
installed services throughout the review.

| Capability | Separate these observations |
|---|---|
| Studio | Document sessions, reviews and conversions versus probes and test workspaces |
| HiveSkills | Catalogue reads, deployment attempts, outcomes and active assignments |
| Magnus | Scheduled executions, disabled schedules, manual runs and retries |
| A2A | Discovery, authenticated task submissions and terminal outcomes |
| Incident tools | Alerts, investigations, responses and occasional recovery use |
| Embermend | Assessments and findings versus mutations. Verify remediation policy is unchanged. |

Record the source, period, aggregate, coverage gaps and owner disposition per row.
A quiet period alone does not justify retirement. Keep standalone recovery and
application sign-in usable even when the integrated UI handles routine operations.

## Release and recovery checklist

- [ ] Review each diff and its exact CI head. Recheck the combined revisions, dependency
      locks, generated contracts, CLI and SDKs, role denials, browser accessibility,
      both UI bundles, privacy and secret checks. Resolve conflicts and rerun affected
      tests before accepting new heads.
- [ ] Build a [private signed pair](CANDIDATES.md) from clean reviewed revisions with
      separate lab trust. Check package integrity, extension provenance, image digests,
      both architecture scans and the previous pair's upgrade path. Leave stable inputs intact.
- [ ] Rehearse guided Ops and linked Agent installs and an upgrade from the prior pair.
      Exercise the gateway enabled and disabled, optional products, standalone clients,
      old configurations, independent restore, a failed upgrade and restart. Validate
      sign-in and denial, enrollment, recovery receipts and heartbeat continuity.
- [ ] For UI changes verify every affected consumer before dropping a distribution.
      Check Cindertrace local sign-in, MFA, isolation, custom pins and rollback. Exercise
      enrollment, rotation and receipt recovery with two linked servers. Check Fleet with
      privileged and restricted users before any standalone dashboard shutdown.
- [ ] After release approval follow [the release procedure](RELEASING.md). Verify
      published bytes against the candidate, refresh the upgrade matrix and check the
      paired manifests with `bash scripts/release/check-suite-release.sh VERSION`.
      Keep previous signed inputs and matching controllers available.
- [ ] After deployment approval confirm target identity, receipt, plan, backup and an
      isolated restore for that owner. Upgrade Ops first, then one linked installation
      at a time. Verify receipt, digest, doctor, Setup, direct browser access, enrollment
      and signed traffic after each step. Keep historical deletion a separate operation.
- [ ] Stop on mismatched identity, missing evidence, access loss, failed heartbeats or
      ambiguous writes. Preserve state and reconcile the operation before retrying.
      Use binary rollback only across supported storage versions. Otherwise restore
      the rehearsed archive with its matching controller and recheck access and data.
- [ ] Recheck sources, packaged images, navigation, processes, listeners and startup
      registrations. Record what shipped, where it runs, retained exceptions, open
      issues, recovery references and the next usage review. Update the operator guides.
