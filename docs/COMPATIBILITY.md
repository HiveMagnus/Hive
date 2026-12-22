# Hive compatibility

Each column lists the pins from one signed release pair. A dash means the component is absent
from that manifest. Optional components appear even when a profile leaves them out.
Follow the [upgrade guide](../UPGRADING.md) before changing versions.

| Installation | Component | Hive 4.1.0 | Hive 4.0.20 |
| --- | --- | --- | --- |
| Ops | Link protocol | 1 | 1 |
| Ops | ardentstudio | 0.17.0 | 0.16.0 |
| Ops | cindertrace | 0.15.0 | 0.14.2 |
| Ops | cindertrace-collector | 0.15.0 | 0.14.2 |
| Ops | cindertrace-postgres | 18.7 | 18.7 |
| Ops | cindertrace-redis | 8.2.12 | 8.2.12 |
| Ops | embermend | 0.10.1 | 0.10.0 |
| Ops | embermend-postgres | 18.7 | 18.7 |
| Ops | embermend-worker | 0.10.1 | 0.10.0 |
| Ops | hive-registry | 2.0.29 | 2.0.29 |
| Ops | hivexui | 0.32.0 | 0.30.1 |
| Ops | ingress | 2.0.14 | 2.0.14 |
| Ops | magnus | 5.1.0 | 4.8.3 |
| Ops | magnus-gateway | 5.1.0 | 4.8.3 |
| Ops | magnus-postgres | 17.12 | 17.12 |
| Ops | magnus-redis | 8.2.12 | 8.2.12 |
| Ops | oathweave | 2.15.0 | 2.14.0 |
| Ops | oathweave-redis | 8.2.12 | 8.2.12 |
| Agents | Link protocol | 1 | 1 |
| Agents | chattermost | 0.15.0 | 0.14.3 |
| Agents | chattermost-postgres | 17.12 | 17.12 |
| Agents | emberfold | 0.11.3 | 0.11.2 |
| Agents | emberpath | 2.17.0 | 2.16.3 |
| Agents | hivemem | 1.21.0 | 1.20.1 |
| Agents | hivemem-qdrant | 1.18.3 | 1.18.3 |
| Agents | hiveskills | 1.15.1 | 1.15.0 |
| Agents | hivexui | 0.32.0 | 0.30.1 |
| Agents | ingress | 2.0.14 | 2.0.14 |
| Agent host | Magnus agent package | 5.1.0 | 4.8.3 |

## Signed manifests and image digests

- Hive 4.1.0 ([Ops](../releases/4.1.0.json), [Agents](../releases/agents/4.1.0.json))
- Hive 4.0.20 ([Ops](../releases/4.0.20.json), [Agents](../releases/agents/4.0.20.json))

Regenerate with `node scripts/release/compatibility.mjs --write` after signing both manifests.
