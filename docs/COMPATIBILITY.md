# Hive compatibility

Each column lists the pins from one signed release pair. A dash means the component is absent
from that manifest. Optional components appear even when a profile leaves them out.
Follow the [upgrade guide](../UPGRADING.md) before changing versions.

| Installation | Component | Hive 4.3.1 | Hive 4.3.0 |
| --- | --- | --- | --- |
| Ops | Link protocol | 1 | 1 |
| Ops | ardentstudio | 0.17.1 | 0.17.1 |
| Ops | cindertrace | 0.15.1 | 0.15.1 |
| Ops | cindertrace-collector | 0.15.1 | 0.15.1 |
| Ops | cindertrace-postgres | 18.7 | 18.7 |
| Ops | cindertrace-redis | 8.2.12 | 8.2.12 |
| Ops | embermend | 0.10.2 | 0.10.2 |
| Ops | embermend-postgres | 18.7 | 18.7 |
| Ops | embermend-worker | 0.10.2 | 0.10.2 |
| Ops | hive-registry | 2.0.30 | 2.0.30 |
| Ops | hivexui | 0.34.0 | 0.34.0 |
| Ops | ingress | 2.0.15 | 2.0.15 |
| Ops | magnus | 5.3.0 | 5.2.2 |
| Ops | magnus-gateway | 5.3.0 | 5.2.2 |
| Ops | magnus-postgres | 17.12 | 17.12 |
| Ops | magnus-redis | 8.2.12 | 8.2.12 |
| Ops | oathweave | 2.15.1 | 2.15.1 |
| Ops | oathweave-redis | 8.2.12 | 8.2.12 |
| Agents | Link protocol | 1 | 1 |
| Agents | chattermost | 0.15.1 | 0.15.1 |
| Agents | chattermost-postgres | 17.12 | 17.12 |
| Agents | emberfold | 0.11.3 | 0.11.3 |
| Agents | emberpath | 2.18.1 | 2.18.1 |
| Agents | hivemem | 1.21.0 | 1.21.0 |
| Agents | hivemem-qdrant | 1.18.3 | 1.18.3 |
| Agents | hiveskills | 1.15.2 | 1.15.2 |
| Agents | hivexui | 0.34.0 | 0.34.0 |
| Agents | ingress | 2.0.15 | 2.0.15 |
| Agent host | Magnus agent package | 5.3.0 | 5.2.2 |

## Signed manifests and image digests

- Hive 4.3.1 ([Ops](../releases/4.3.1.json), [Agents](../releases/agents/4.3.1.json))
- Hive 4.3.0 ([Ops](../releases/4.3.0.json), [Agents](../releases/agents/4.3.0.json))

Regenerate with `node scripts/release/compatibility.mjs --write` after signing both manifests.
