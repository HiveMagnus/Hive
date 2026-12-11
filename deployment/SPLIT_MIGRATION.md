# Preparing a Hive split rehearsal

Read the bridge version from the matching signed Ops and Agents manifests. The Ops
configuration retains the original installation ID, origin and directory. The proposed Agent
server has its own ID, origin and non-overlapping directory. Review ownership for every source
component before preparing any data.

```sh
./hive.sh migrate-split plan --config bridge.json --ops-config ops.json --agents-config agents.json
```

Use a protected local copy of the verified backup and a new private workspace outside either
installation. The backup directory contains the receipt and archive from the same backup. For a separately
signed lab candidate, pass the original bridge files with `--manifest`, `--signature` and
`--trust-key`. The two targets use the publisher key in the lab controller bundle. The
preparation command verifies the archive identity and checksums, restores the files, divides them by
ownership and emits internal-network candidate definitions without published ports. Use the
backup host's `LC_COLLATE` for this command. Legacy receipts record filenames in that locale's
sort order.

```sh
./hive.sh migrate-split prepare-rehearsal --config bridge.json --ops-config ops.json \
  --agents-config agents.json --backup-directory /srv/hive-lab/backup --workspace /srv/hive-lab/rehearsal
```

After stopping the isolated Ops services, compare the restored identity database with its archived
baseline. The comparison checks account and passkey records, including password hashes and
passkey public keys. Its output contains counts and release evidence only.

```sh
./hive.sh migrate-split verify-identity --config bridge.json --ops-config ops.json \
  --agents-config agents.json --workspace /srv/hive-lab/rehearsal
```

Use browser sign-in with the existing Ops origin to verify credential usability. Keep the original
bridge backup and the matching signed release. Before rollout, the full
rehearsal must verify existing identity access, product record counts, native profile placement
and recovery from that backup in the lab.
