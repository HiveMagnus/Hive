# Hive compatibility

Each column lists the pins from one signed release pair. A dash means the component is absent
from that manifest. Optional components appear even when a profile leaves them out.
Follow the [upgrade guide](../UPGRADING.md) before changing versions.

| Installation | Component | Hive 4.0.13 | Hive 4.0.12 |
| --- | --- | --- | --- |
| Ops | Link protocol | 1 | 1 |
| Ops | ardentstudio | 0.15.0 | 0.15.0 |
| Ops | cindertrace | 0.14.1 | 0.14.1 |
| Ops | cindertrace-collector | 0.14.1 | 0.14.1 |
| Ops | cindertrace-postgres | 18.7 | 18.7 |
| Ops | cindertrace-redis | 8.2.12 | 8.2.12 |
| Ops | embermend | 0.9.0 | 0.9.0 |
| Ops | embermend-postgres | 18.7 | 18.7 |
| Ops | embermend-worker | 0.9.0 | 0.9.0 |
| Ops | hive-registry | 1.10.0 | 1.10.0 |
| Ops | hivexui | 0.27.0 | 0.27.0 |
| Ops | ingress | 2.0.12 | 2.0.12 |
| Ops | magnus | 4.7.0 | 4.7.0 |
| Ops | magnus-gateway | 4.7.0 | 4.7.0 |
| Ops | magnus-postgres | 17.12 | 17.12 |
| Ops | magnus-redis | 8.2.12 | 8.2.12 |
| Ops | oathweave | 2.13.0 | 2.13.0 |
| Ops | oathweave-redis | 8.2.12 | 8.2.12 |
| Agents | Link protocol | 1 | 1 |
| Agents | chattermost | 0.14.0 | 0.14.0 |
| Agents | chattermost-postgres | 17.12 | 17.12 |
| Agents | emberfold | 0.11.0 | 0.11.0 |
| Agents | emberpath | 2.16.1 | 2.16.0 |
| Agents | hivemem | 1.19.0 | 1.18.0 |
| Agents | hivemem-qdrant | 1.18.3 | 1.18.3 |
| Agents | hiveskills | 1.15.0 | 1.15.0 |
| Agents | hivexui | 0.27.0 | 0.27.0 |
| Agents | ingress | 2.0.12 | 2.0.12 |
| Agent host | Magnus agent package | 4.7.0 | 4.7.0 |

## Signed manifests and image digests

- Hive 4.0.13 ([Ops](../releases/4.0.13.json), [Agents](../releases/agents/4.0.13.json))
- Hive 4.0.12 ([Ops](../releases/4.0.12.json), [Agents](../releases/agents/4.0.12.json))

Regenerate with `node scripts/release/compatibility.mjs --write` after signing both manifests.
