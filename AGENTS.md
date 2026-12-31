# Agent Instructions

This repository is the **Hive suite controller**: `hive.sh` installs and manages the Hive:Magnus
products (Oathweave, Emberpath, HiveMem, HiveSkills, HiveXUI, Magnus and the others) from signed
release manifests. It holds no product code; each product lives in its own repository and is
pinned here by image digest. See [docs/HIVE_ARCHITECTURE.md](docs/HIVE_ARCHITECTURE.md).

## Public repository safeguards

- Read applicable `AGENTS.local.md` privately. Never commit, quote or copy local instructions
  (including `CLAUDE.local.md`), secrets, environment files except `.env.example`, keys,
  certificates, databases, backups, credentials or local state into public material.
- Keep real hosts, IPs, domains, user paths, account IDs, fingerprints, personal emails and
  private project names out of code, examples, fixtures, commits and PRs. Use synthetic data,
  `example.com`, documentation addresses and `$HOME`. Ask if unsure.
- Read configuration from the environment. Fail on missing required secrets. First installs
  may generate strong random secrets. Never ship fallbacks or force-add ignored files.
- Install hooks once with `npm run hooks:install` and pinned Gitleaks with
  `bash scripts/install-gitleaks.sh`. Keep optional private regexes in ignored `.private-terms`.
  Hooks check staged files, messages and outgoing history for private data and secrets.
  Never bypass or weaken them. Remove sensitive data or fix a faulty check in separate review.

## Repository layout

- `hive.sh` launches the strict Bash controller in `scripts/suite/`. The TypeScript
  installation catalog lives in `services/hive-registry/`. HiveSkills has its own registry.
- For Hive 4 distinguish Ops and linked Agent servers. See [Agent operations](deployment/AGENT_SERVERS.md),
  [retired Suite 3 migration](deployment/SPLIT_MIGRATION.md) and [upgrade paths](UPGRADING.md).
  Keep both kinds’ configurations, backup evidence and signed manifests distinct.
- `scripts/release/` builds and checks releases. Treat signed artifacts under `releases/`,
  including `agents/`, as immutable. Publisher trust lives in `trust/`.
- `deployment/` contains images, ingress and runbooks. See `examples/` for schemas and
  `docs/acceptance/` for dated evidence. Run `npm run bootstrap` for Registry dependencies and hooks.

## Engineering conventions

- Match the style of the file you are editing. Controller code is strict Bash (`set -Eeuo pipefail`)
  and the Hive Registry is strict TypeScript.
- Add or update tests with every behaviour change. Security-relevant fixes need a regression test.
- Changing a file listed in `hive_runtime_files` (`scripts/suite/controller.sh`) changes the
  controller digest that the next signed release pins.
- Note user-facing changes in `CHANGELOG.md`, and upgrade steps in a new `UPGRADING.md` section.
- Use Conventional Commits (`feat:`, `fix(suite):`, `docs:` and so on).

## Fresh-install end-to-end testing

- Test the user entry point on the fresh target host: run `./hive.sh --release latest` (or an
  explicitly selected signed release) in a real interactive terminal as the intended operator.
  An SSH session with a PTY is fine. Follow [the guided setup](deployment/QUICKSTART.md#guided-local-setup).
- Let the installer offer and perform prerequisite installation, Docker group activation,
  installation-directory creation, HTTPS certificate setup and renewal, optional terminal
  account/key preparation, and Magnus host-agent installation. When the agent needs Node.js,
  exercise the installer's Node.js installation path too. Do not install these beforehand or
  invoke the preparation helpers separately to make the end-to-end run pass.
- Start with only the access/bootstrap requirements needed to reach and launch the installer
  (such as SSH, a sudo-capable account and Git). Tailscale is optional and its installation/login
  is external to Hive; automatic certificate setup requires an existing eligible Tailscale
  connection. For other HTTPS sources, supply the certificate and key as documented. Record
  pre-existing dependencies so they are not mistaken for installer coverage.
- A saved `--config`, `--non-interactive`, or custom manifest/signature/trust-key arguments bypass
  guided preparation. Test those paths separately; they do not replace a fresh interactive run.
  If setup fails, retain its protected evidence, fix the installer, and repeat the affected path
  on a fresh lab baseline when authorized. Do not conceal a failure with manual preparation.
- Verify the resulting browser sign-in, selected products and Magnus node workflows, including
  the setup checklist. Keep credentials and private transcripts outside tracked files. Report
  which setup steps the installer actually performed and any steps that remain untested.

## Gates

Use Node.js from `.nvmrc` (`nvm use`; the engines allow `^24.22.3 || ^26.13.1`), Python 3, jq and
ripgrep. Run these before every commit or pull request:

```bash
npm run typecheck
npm test               # also runs check:release-docs (see below)
npm run scan:secrets
npm run check:private
```

CI also runs `npm run build`, `npm run scripts:check`, `npm run tls:check`, `npm run actions:check`,
`npm run audit:production` and the ingress round trips (`npm run test:suite:ingress`, which needs
Docker). The `test:suite:*` round trips are slower and need Docker; run the ones your change
touches.

## Stable release policy

- Publish at most one stable Hive release per calendar day. Individual products and plugins
  have no daily limit. Release only when needed. Batch ready changes together.
  Use SemVer for fixes, features and breaking changes.
- Prioritize critical security, installation and authentication fixes within the daily limit.
  Keep all required reviews, tests, signatures and publishing approvals.
- Merge documentation and housekeeping to `main` without cutting a release.
- Test exact `main` commits privately without public tags or publication. Never move release tags.

Use signed candidates for controller lab tests. Keep production trust and `latest`
unchanged. A candidate does not replace acceptance of the published installer.

## Releases and known gotchas

- A suite release is a signed manifest, built and checked as [docs/RELEASING.md](docs/RELEASING.md)
  describes. Signing happens offline with the maintainer's key: do not tag, publish images or
  create releases unless the maintainer asks.
- `npm run check:release-docs` requires the install examples in `README.md`,
  `deployment/README.md` and `deployment/QUICKSTART.md` to name the newest release in `releases/`.
  A release commit updates them.
- Update `deployment/upgrade-matrix.json` and run `node scripts/release/upgrade-matrix.mjs --write`.
  Keep release headings stable for links. See [recovery CI](docs/ci-recovery.md) for test scope.
- `scripts/test-suite.json` entries with `"seconds"` start first, longest first. Give a new test
  that takes over a minute on CI its typical duration there.
- `npm run test:suite` runs the commands listed in `scripts/test-suite.json` in parallel
  (`HIVE_TEST_JOBS`, default 4) and lists every failure at the end. Add a new controller test
  there; `node scripts/run-tests.mjs suite NAME` runs the matching entries only.
