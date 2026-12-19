# One Brand. One Menu. Hundreds of Outlets. Different Rules.

> An independent backend MVP inspired by Delivery Hero’s [restaurant-chain catalog challenge](https://deliveryhero.jobs/blog/were-building-the-worlds-greatest-food-catalog/).

Picture a burger chain with one central menu and hundreds of outlets. A customer should see one correct menu for their outlet, even when that outlet has a local price, a different opening schedule, or a temporarily unavailable item.

The difficult part is not storing a Burger. It is changing the chain’s Burger without erasing the decisions an individual outlet has made—and then reliably carrying that change across independent services.

## Watch the system work

| Recording | What it shows | Run it yourself |
| --- | --- | --- |
| [01 — Shared Catalog and Outlet Overrides](<Demo%20Recordings/demo_happy_path.mp4>) | A shared catalog update reaches three outlets without overwriting a local price or availability decision. | `.\scripts\demo-happy-path.ps1 -Auto` |
| [02 — Failure Recovery and Event Consistency](<Demo%20Recordings/demo_outage_recovery.mp4>) | Redis fallback, Kafka/outbox recovery, duplicate delivery, stale-event rejection, and read-model readiness. | `.\scripts\demo-failure-scenarios.ps1 -Auto` |
| [03 — Composed Menus and Modifiers](<Demo%20Recordings/demo_composed_menu_happy_path.mp4>) | A bounded nested menu, modifiers, bundle replacement, and asynchronous propagation. | `.\scripts\demo-composed-menu.ps1 -Auto` |
| [04 — Catalog Validation and Eligibility Cascades](<Demo%20Recordings/demo_composed_menu_non_happy_path.mp4>) | Rejected invalid graph changes and customer-facing effects of child availability, visibility, and archival. | `.\scripts\demo-composed-menu-non-happy-path.ps1 -Auto` |

The first two recordings are the fastest route through the core business and
reliability story. The latter two cover composed-menu behavior in more depth.

## Start here: see it work in about 15 minutes

Please start with these
four scripts. There is deliberately no frontend to click through: the terminal
shows the business change, follows it across the services, and checks the
result a customer would receive.

Start the local stack once, then run the demonstrations. Each one creates its
own Catalog data, waits for Kafka propagation instead of assuming it is
instant, and checks durable state only for evidence. A failed assertion stops
the script with a non-zero exit code, so a green result is something the
running system actually proved.

```powershell
docker compose up -d --build

# Shared catalog, outlet onboarding, sparse overrides, and a parent price change.
.\scripts\demo-happy-path.ps1 -Auto

# Redis fallback, Kafka/outbox recovery, duplicate and stale events, and read-model DB readiness.
.\scripts\demo-failure-scenarios.ps1 -Auto

# A three-hop composed menu, modifiers, replacement of a child list, and event propagation.
.\scripts\demo-composed-menu.ps1 -Auto

# Invalid graph changes plus required-child availability, visibility, and archive cascades.
.\scripts\demo-composed-menu-non-happy-path.ps1 -Auto
```

## The challenge in one menu change

The chain raises the base price of a Classic Burger from **€10** to **€12**.

| Menu item | Brand catalog before | Outlet A | Airport outlet | Outlet C |
| --- | ---: | ---: | ---: | ---: |
| Classic Burger | €10 | €10 | €11 local price | €10 |
| After the chain update | €12 | **€12** | **€11** | **€12** |

Outlet A and C inherit the new value. The airport outlet keeps its sparse local override. Similar rules apply to availability, visibility, weekly schedules, seasonal availability, modifiers, and bounded bundle structures.

This repository runs the two services that solve that problem locally and documents the engineering evidence around them.

## What I built

The platform gives the Catalog Command Service ownership of business data and gives the Effective Menu Service ownership of a customer-ready, per-outlet read model. The services have separate PostgreSQL databases; neither reads the other service’s tables.

| Part | Responsibility |
| --- | --- |
| [Catalog Command Service](https://github.com/visheshupadhyay/global-food-catalog-platform) | Validates catalog changes, shared-menu rules, schedules, modifiers, bundles, outlet activation, and writes durable outbox events. |
| [Effective Menu Service](https://github.com/visheshupadhyay/effective-menu-service) | Consumes versioned Catalog events, keeps one materialized menu snapshot per outlet, and serves the customer API. |
| This integration repository | Starts the local platform, contains the reconciliation diagnostic, failure runbook, benchmark record, and integration CI workflow. |

The technology choices support a specific job: Spring Boot for the service boundary, PostgreSQL for durable command/read-model state, Kafka for asynchronous propagation, Redis for optional cache-aside reads, Docker Compose for a reproducible local stack, and Testcontainers-backed integration tests where a real dependency matters.

## Architecture at a glance

```mermaid
flowchart LR
    Admin[Admin / Catalog API] --> Catalog[Catalog Command Service]
    Catalog -->|one transaction: catalog change + outbox row| CatalogDb[(Catalog PostgreSQL)]
    CatalogDb --> Worker[Outbox delivery worker]
    Worker --> Kafka[(Kafka)]
    Kafka --> Consumer[Effective Menu consumer]
    Consumer --> ReadDb[(Effective Menu PostgreSQL<br/>per-outlet snapshots)]
    Customer[Customer] --> Api[Customer Menu API]
    Api --> Cache[(Redis cache)]
    Cache -->|cache miss or Redis failure| ReadDb
```

Catalog PostgreSQL is authoritative for catalogue decisions. Effective Menu PostgreSQL is authoritative for the derived customer-serving snapshot. Redis is deliberately disposable: it may improve reads, but it is never the source of truth.

## Engineering beyond the happy path

These are the failure modes that shaped the design. Each is backed by implementation and tests—not by an assumption that distributed systems behave perfectly.

### A catalog write succeeds while Kafka is unavailable

**Failure.** A price update could commit in Catalog, then be lost before Effective Menu learns about it.

**Decision.** The Catalog transaction persists the business change and its outbox record together. A scheduled worker claims pending records and sends them to Kafka later. On delivery failure, the record is retried with backoff; after the configured retry limit it moves to a DLQ state for investigation or controlled replay.

This is delivery intent with at-least-once semantics, not end-to-end exactly-once processing. Consumers must tolerate duplicates.

Relevant implementation and tests: [outbox writer](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/event/application/CatalogEventOutboxWriter.java), [delivery service](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/event/delivery/OutboxDeliveryService.java), [replay service](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/event/application/OutboxEventReplayService.java), and [delivery tests](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/test/java/com/vishesh/foodcatalog/catalog/event/delivery/OutboxDeliveryServiceTest.java).

### Kafka delivers a message twice—or late

**Failure.** Retries and consumer restarts make duplicate delivery normal. A version 4 event can also arrive after version 5.

**Decision.** Effective Menu records processed event IDs and stores the last applied Catalog version beside each item in the outlet snapshot. A duplicate is ignored. A stale event is recorded as handled but cannot replace newer state or evict the newer cache entry.

Processing history and per-item version metadata add storage and code-path complexity, but make at-least-once delivery safe for the materialized read model.

Relevant implementation and tests: [event handler](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/main/java/com/vishesh/effectivemenu/catalog/event/application/DefaultMenuItemChangedEventHandler.java), [processed-event persistence](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/main/java/com/vishesh/effectivemenu/catalog/event/persistence/ProcessedEventPersistenceAdapter.java), and [handler tests](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/test/java/com/vishesh/effectivemenu/catalog/event/application/DefaultMenuItemChangedEventHandlerTest.java).

### Redis disappears during customer traffic

**Failure.** A cache outage must not turn a correct menu into an outage.

**Decision.** The customer read path is cache-aside. Cache read, write, eviction, and malformed-JSON failures are measured and logged; the service falls back to its durable PostgreSQL snapshot. A short-lived Redis lock reduces duplicate database work when many requests miss the same key.

A Redis outage increases database load and latency. It preserves response semantics only while the effective snapshot exists in PostgreSQL.

Relevant implementation and tests: [cache implementation](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/main/java/com/vishesh/effectivemenu/snapshot/cache/EffectiveMenuCache.java), [snapshot service](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/main/java/com/vishesh/effectivemenu/snapshot/application/EffectiveMenuSnapshotService.java), and [Redis integration tests](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/test/java/com/vishesh/effectivemenu/snapshot/cache/EffectiveMenuCacheRedisIntegrationTest.java).

### Two administrators edit the same item

**Failure.** An older screen can submit a price change after somebody else has already changed availability or visibility.

**Decision.** Catalog commands carry an expected version. A stale version is rejected instead of silently overwriting the newer aggregate. Sparse update fields mean an administrator changes only the values they supplied.

Clients must read and send the current version, and users occasionally need to refresh before retrying their change.

Relevant implementation and tests: [Catalog update flow](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/application/MenuItemService.java) and [service tests](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/test/java/com/vishesh/foodcatalog/catalog/application/MenuItemServiceTest.java).

### A new outlet becomes visible with no menu

**Failure.** Marking an outlet active before publishing its first complete menu can leave customers with an empty or unknown snapshot.

**Decision.** Outlet activation assembles the complete initial menu, changes the outlet to `ACTIVE`, and persists an `OUTLET_MENU_INITIALIZED` outbox event in one transaction. Repeating activation is harmless and does not create a second onboarding event. Effective Menu routes that complete event to a dedicated initialization handler.

Onboarding requires an initial full snapshot; later item changes remain smaller, sparse events.

Relevant implementation and tests: [Catalog activation transaction](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/application/OutletService.java), [rollback test](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/test/java/com/vishesh/foodcatalog/catalog/application/OutletActivationRollbackIntegrationTest.java), [Kafka routing](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/main/java/com/vishesh/effectivemenu/catalog/event/infrastructure/MenuItemChangedKafkaConsumer.java), and [initialization handler tests](https://github.com/visheshupadhyay/effective-menu-service/blob/main/src/test/java/com/vishesh/effectivemenu/catalog/event/application/DefaultOutletMenuInitializedEventHandlerTest.java).

### Detecting drift rather than pretending it cannot happen

The Catalog reconciliation endpoint compares expected Catalog state with the Effective Menu state and reports a missing snapshot, stale snapshot, field mismatch, or match. It is a diagnostic, not an automatic repair mechanism.

Relevant implementation and tests: [reconciliation service](https://github.com/visheshupadhyay/global-food-catalog-platform/blob/main/src/main/java/com/vishesh/foodcatalog/catalog/reconciliation/ReconciliationService.java) and the executable [smoke test](scripts/reconciliation-smoke-test.ps1).

## Engineering experiments: what the numbers actually say

The recorded measurements are local Docker experiments, not production capacity claims. They are useful because they changed design assumptions rather than because they produce an impressive headline number.

| Question | Recorded observation | Engineering takeaway |
| --- | --- | --- |
| Does a larger PostgreSQL pool automatically help? | The recorded 15-second k6 run with a larger pool performed worse than the original run. | Do not tune connection counts blindly; investigate request threads, Docker networking, payloads, and the load generator. |
| Does response size matter? | A one-item response (~1 KB) sustained more traffic than the 50-item (~5.4 KB) snapshot in the recorded runs. | Payload transfer is a meaningful part of the local bottleneck. |
| Does a warm Redis cache help latency? | The cache-enabled run recorded lower average and tail latency than the comparable uncached run. | Cache results are promising, but local runs are not a controlled production benchmark. |
| Is one million requests proven? | No. Endurance runs were stopped after connection timeouts. | The project explicitly does not claim million-request continuous capacity. |

## Explore the system

### Run it locally

Prerequisites: Docker Desktop. Java 21 and Maven are needed only to run the service test suites locally. Keep these sibling directories together:

```text
Java-Backend/
├── global-food-catalog-platform/
├── effective-menu-service/
└── deliveryhero-platform-integration/
```

```powershell
cd deliveryhero-platform-integration
docker compose up -d --build
docker compose ps

curl.exe -s http://localhost:8080/actuator/health/readiness
curl.exe -s http://localhost:8081/actuator/health/readiness
```

| Component | Local address |
| --- | --- |
| Catalog Command API | `http://localhost:8080` |
| Effective Menu API | `http://localhost:8081` |
| Catalog PostgreSQL | `localhost:5435` |
| Effective Menu PostgreSQL | `localhost:5434` |
| Kafka | `localhost:9092` |
| Redis | `localhost:6379` |

### See it working - no frontend required

These PowerShell demonstrations use the running services rather than seeded
business tables. Each run creates uniquely named Catalog data, follows the
asynchronous result with bounded polling, and fails with a non-zero exit code
when an assertion is not met.

```powershell
# Build the current sibling service sources, then wait for both readiness endpoints.
docker compose up -d --build

# Shared menu → three outlets → sparse overrides → shared price update → customer menus
.\scripts\demo-happy-path.ps1 -Auto

# Controlled Redis, Kafka, duplicate-event, stale-event, and read-model database scenarios
.\scripts\demo-failure-scenarios.ps1 -Auto
```

The failure demonstration operates only on the local `default` or
`desktop-linux` Docker context. It restores any dependency it stopped in a
`finally` block; do not forcibly terminate it during a scenario. Run one
scenario when reviewing a particular mechanism:

```powershell
.\scripts\demo-failure-scenarios.ps1 -Scenario Kafka -Auto
.\scripts\demo-failure-scenarios.ps1 -Scenario Redis -NoColor
```

Use `-Verbose` with either script to show the HTTP details behind the concise
terminal narrative. The stale-event check replays a real older outbox payload
with only a new delivery ID, so it reaches the version check rather than the
duplicate-event check.

### Explore a composed menu

The platform also supports bounded composition: a bundle may contain up to 25
direct children, the resolved tree may contain up to 250 components, and a
root may be nested through at most three bundle-child hops. These limits are
intentional safeguards rather than a claim of unlimited product nesting.

```powershell
# Grand Feast -> Family Box -> Burger Meal -> products, plus Burger modifiers
.\scripts\demo-composed-menu.ps1 -Auto

# Cycle, depth, optimistic-lock, duplicate-child, ownership, and eligibility-cascade checks
.\scripts\demo-composed-menu-non-happy-path.ps1 -Auto
```

The second command submits invalid changes through the public Catalog API and
asserts that the original customer menu remains correct. It does not stop
Docker dependencies or delete data.

### Follow the evidence

- [Catalog Command Service](https://github.com/visheshupadhyay/global-food-catalog-platform) — command-side rules, outbox, retries, schedules, modifiers, bundles, and outlet onboarding.
- [Effective Menu Service](https://github.com/visheshupadhyay/effective-menu-service) — Kafka consumption, version-aware snapshots, read-time availability, Redis fallback, and customer API.
- [Failure and recovery runbook](FAILURE_RECOVERY.md) — local PostgreSQL, Kafka, and Redis failure exercises.
- [Reconciliation smoke test](scripts/reconciliation-smoke-test.ps1) — a diagnostic `MISSING_SNAPSHOT → MATCH` check. It intentionally seeds local PostgreSQL fixtures; it does **not** prove the complete business-event path.
- [Read benchmark record](BENCHMARKS.md) and [load tests](load-tests/) — experiment details and repeatable load commands.

To run the service suites:

```powershell
cd ..\global-food-catalog-platform
mvn test

cd ..\effective-menu-service
mvn test
```
