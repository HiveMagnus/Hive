# Hive 4 patch regression checks

On 2026-12-12 the controller tests used by hosted CI were replayed locally on
the parent of each repair and on the repair itself. Each test failed on the parent
and passed with the fix. These checks run under `npm test`. The split rehearsal
uses both en_US.UTF-8 and C.UTF-8. CI now explicitly requires that locale pair.

| Defect | First passing commit | Test | Parent failure |
|---|---|---|---|
| Restored mount ownership | ac4e08d | scripts/suite/migrate-split.test.sh | Missing ownership normalization |
| Legacy digest ordering | ac4e08d | scripts/suite/migrate-split.test.sh | Rehearsal rejected the correct restored tree |
| Ingress cannot read Ops CA | 7aa8521 | scripts/suite/migrate-split.test.sh | Preflight accepted unreadable trust |
| Same image, revised storage format | 08fe852 | services/hive-registry/src/app.test.ts | Old format retained |
| Linked Agent upgrade | eec0a60 | scripts/suite/agent-upgrade.test.sh | Controller refused the upgrade |
| Tailscale public root | 6f20620 | scripts/console-certificate.test.sh | Trusted chain refused |
| Filter order | 6f20620 | scripts/suite/firewall-host.test.sh | Relied on the position of DOCKER-USER |
| Multiple management networks | fb1f573 | scripts/suite/controller.test.sh | Incorrect Caddy address list |
| Tailnet source preservation | 7f007ff | scripts/suite/firewall-host.test.sh | Missing postrouting rule |

To repeat a comparison, extract each tree with `git archive` into a separate
temporary directory and copy the test from the repair into the parent tree.
Run the shell file with Bash. For Registry install its locked dependencies, build
it and select the test named `reconciles the signed storage format` with Node’s
test runner. For the locale comparison alone, apply only the final locale hunk
of the test diff to the parent so the earlier ownership assertion does not stop
the run first. The firewall ordering change was in #401. #400 documented audit
coverage and contained no firewall code.
