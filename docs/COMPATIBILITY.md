# Hive compatibility

Each column lists the pins from one signed release pair. A dash means the component is absent
from that manifest. Optional components appear even when a profile leaves them out.
Follow the [upgrade guide](../UPGRADING.md) before changing versions.

| Installation | Component | Hive 4.2.0 | Hive 4.1.1 |
| --- | --- | --- | --- |
| Ops | Link protocol | 1 | 1 |
| Ops | ardentstudio | 0.17.1 | 0.17.0 |
| Ops | cindertrace | 0.15.0 | 0.15.0 |
| Ops | cindertrace-collector | 0.15.0 | 0.15.0 |
| Ops | cindertrace-postgres | 18.7 | 18.7 |
| Ops | cindertrace-redis | 8.2.12 | 8.2.12 |
| Ops | embermend | 0.10.1 | 0.10.1 |
| Ops | embermend-postgres | 18.7 | 18.7 |
| Ops | embermend-worker | 0.10.1 | 0.10.1 |
| Ops | hive-registry | 2.0.29 | 2.0.29 |
| Ops | hivexui | 0.33.0 | 0.32.0 |
| Ops | ingress | 2.0.14 | 2.0.14 |
| Ops | magnus | 5.2.0 | 5.1.0 |
| Ops | magnus-gateway | 5.2.0 | 5.1.0 |
| Ops | magnus-postgres | 17.12 | 17.12 |
| Ops | magnus-redis | 8.2.12 | 8.2.12 |
| Ops | oathweave | 2.15.1 | 2.15.0 |
| Ops | oathweave-redis | 8.2.12 | 8.2.12 |
| Agents | Link protocol | 1 | 1 |
| Agents | chattermost | 0.15.0 | 0.15.0 |
| Agents | chattermost-postgres | 17.12 | 17.12 |
| Agents | emberfold | 0.11.3 | 0.11.3 |
| Agents | emberpath | 2.18.0 | 2.17.0 |
| Agents | hivemem | 1.21.0 | 1.21.0 |
| Agents | hivemem-qdrant | 1.18.3 | 1.18.3 |
| Agents | hiveskills | 1.15.1 | 1.15.1 |
| Agents | hivexui | 0.33.0 | 0.32.0 |
| Agents | ingress | 2.0.14 | 2.0.14 |
| Agent host | Magnus agent package | 5.2.0 | 5.1.0 |

## Signed manifests and image digests

- Hive 4.2.0 ([Ops](../releases/4.2.0.json), [Agents](../releases/agents/4.2.0.json))
- Hive 4.1.1 ([Ops](../releases/4.1.1.json), [Agents](../releases/agents/4.1.1.json))

Regenerate with `node scripts/release/compatibility.mjs --write` after signing both manifests.
