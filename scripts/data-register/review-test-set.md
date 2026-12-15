# Review test set: what catches each deferred finding

The 136 findings phase 1b deferred (session 341 evidence entries 2, 4 and 6, written `e2#N`, `e4#N`, `e6#N`) are the test set for the read-layer primitives (brief `workstreams/data-estate/briefs/2026-12-read-layer-primitives.md` in the brain repository).
Each finding's pattern is the brief's.

States:

- **caught**: the named test or tool fails on the defect and passes on the fix.
- **primitive**: the primitive that prevents it is in place; no test names this finding.
- **fixed**: the recipe was fixed; no test names this finding.
- **partly**: part of the defect is caught; the note says which part is not.
- **open**: nothing catches it yet; it returns to step 1 in the next phase.

The Codex review of this session (evidence entry 2) showed that several rows first marked caught were not: their tests pass with the defect restored, or exercise only the primitive.
Those rows now say so and name the review finding.

The static check (`internal/collect/lint_test.go`) reported 161 findings on phase 1b's collector.
Session 369 moved it to the package boundary: `source` exports no raw accessor, so a raw read does not compile, and `TestSourceExportsNoRawRead` refuses any export that hands out a bare Go value unless its reason is listed.
The remaining rules resolve calls through type information and are held by `testdata/lintbad`, code written to each bypass of Codex review 345 #14 (`TestStaticCheckFlagsBadCode`).
It reports two allowlisted exact matches (an API kind and a CSI driver name).

The generator (`internal/collect/generator_test.go`) runs 368 well-formed wrong answers against the fake cluster.
Each has a committed expectation (`testdata/generator.json`): the run stops, or exactly the named values change, to not read or to a conflict, and nothing else changes.
`TestBrokenCollectors` requires it to fail on two deliberately broken collectors.
The generator compares each faulted run with the healthy one, so a formula wrong in both passes it; `TestHealthyValuesByHand` states the healthy run's numbers as formulas over the fake world's inputs (session 466, Codex review 369 #3).

Every row marked caught or partly names a defect restored in `internal/collect/restore_table_test.go`.
`DATA_REGISTER_RESTORE=1 go test -run TestRestoredDefects ./internal/collect` restores each through `go test -overlay` and requires the cited test to fail; in session 369 all 51 did, and in session 466 every one of the table's rows did, a panic or a timeout counting as no catch (Codex review 466 #8).
Rows whose credit did not hold were corrected or given a test: e2#49 (the size cap), e4#63 (the generator, not the primitive's test), e4#73, e4#19 and e4#38.

Totals: caught 67, fixed 4, open 44, partly 9, primitive 12.

| Finding | Pattern | Title | State | Caught by, or why not |
|---|---|---|---|---|
| e2#38 | P1 | The hand-written instant-vector decoder accepts samples with no metric object | caught | `TestVectorSampleNeedsMetric` |
| e2#39 | P1 | An unidentifiable vector sample leaves potentially ambiguous keys measured | caught | `TestKeyedMissingLabelIsShape` |
| e4#2 | P1 | Alert rules can put withheld stream names into REPORT.md | primitive | `TestNATSIdentity`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#4 | P1 | Phase 1 redaction placeholders can block snapshot upgrades | primitive | `TestKubeIdentity`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#6 | P1 | The primary selector accepts a pod that fails its own identity checks | primitive | `TestKubeIdentity`, `TestKubeSelectChecksLabels`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#9 | P1 | The database restart check accepts an unverified primary | primitive | `TestKubeIdentity`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#28 | P1 | Named Kubernetes reads accept the wrong resource type | primitive | `TestKubeIdentity`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named; session 466: each object's kind is checked with its API group (a Longhorn Node is not a Node), and a list must be one whole list (its envelope, no continue token or remaining count, 345 #6) |
| e4#29 | P1 | Kubernetes list reads accept conflicting object identities | caught | `TestKubeIdentity` |
| e4#30 | P1 | The NATS read lost its nonempty server identity check | caught | `TestNATSIdentity` |
| e4#34 | P1 | NATS authority is assigned without verifying the account or server | caught | `TestNATSIdentity` |
| e2#66 | P2 | A recreated PVC can inherit its predecessor's growth history | caught | `TestMetricAttribution` (session 369): growth reaches back only within the claim's own life (a sample older than the claim is its predecessor's) |
| e4#3 | P2 | The log workload inventory publishes names and activity from other tenants | caught | `TestLogScope` (session 369): the log query asks only for the register's namespaces, an answer holding another is refused, and a workload is named only if declared and running in scope; `TestNamesN` |
| e4#8 | P2 | Longhorn health can be attributed to the wrong bound volume | primitive | `TestBoundPV`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#15 | P2 | CronJob ownership accepts incomplete and contradictory references | caught | `TestControlledBy` |
| e4#39 | P2 | PVC growth can compare two different incarnations of a claim | caught | `TestMetricAttribution` (session 369): growth reaches back only within the claim's own life (a sample older than the claim is its predecessor's) |
| e4#50 | P2 | CronJob run selection accepts incomplete or contradictory ownership | primitive | `TestControlledBy`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#73 | P2 | PVC owners depend on list order and inferred Deployment names | caught | `TestClaimOwnerNeedsAgreement` (pods listed in either order with different owners); `TestControlledBy` (owners compared by uid); the Deployment is read from the ReplicaSet's own controller reference |
| e2#32 | P3 | Node disk metrics resolve ambiguous matches by overwrite | caught | `TestKeyedByDerivedCollision` |
| e2#40 | P3 | Duplicate Prometheus series inflate disk and ingest readings | caught | `TestExpositionDuplicates` |
| e2#41 | P3 | A flag label can be accepted from an ambiguous exposition | caught | `TestExpositionDuplicates` |
| e2#64 | P3 | Node filesystem readings can be selected by map iteration order | caught | `TestKeyedByDerivedCollision` |
| e4#17 | P3 | Consumer authority can ignore a conflicting duplicate and publish stale state | caught | `TestGenerator`: its oracle names what each wrong answer must invalidate (session 369); restored first-row-wins for duplicate consumers fails it (the `jsz nats-0` duplicate consumer) |
| e4#23 | P3 | Duplicate SQL keys silently change continuous-aggregate attribution | primitive | `TestIndex`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#35 | P3 | Duplicate consumers bypass the competing-leader check | caught | `TestGenerator`: its oracle names what each wrong answer must invalidate (session 369); restored, a consumer listed twice on another copy that is not a conflict fails it |
| e4#41 | P3 | VictoriaTraces exposition accepts duplicate series and ambiguous flags | caught | `TestExpositionDuplicates` |
| e4#45 | P3 | Node filesystem metrics collapse distinct endpoints | caught | `TestKeyedByDerivedCollision` |
| e4#55 | P3 | etcd identity conflicts are incomplete and can be silent | caught | `TestKubeIdentity` (two objects with one name refuse the read); `TestGenerator` duplicate items on the etcd read |
| e4#56 | P3 | Ambiguous inventory lookups silently choose the first row | primitive | `TestIndex`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e4#57 | P3 | NATS consumer measurements survive a duplicate consumer identity | caught | `TestGenerator`: its oracle names what each wrong answer must invalidate (session 369); restored first-row-wins for duplicate consumers fails it |
| e4#63 | P3 | Node disk measurements depend on address and sample order | caught | `TestGenerator` (a node with a second InternalIP); `TestMetricAttribution` (no maximum by address; an address two nodes report joins neither); `source.NodeIP` takes exactly one InternalIP. `TestKeyedByDerivedCollision` covers only the primitive: it passes with the site restored |
| e4#67 | P3 | Node condition and image decoding publishes values after a conflict or shape error | caught | `TestCondition`; images are grouped by shared alias (`source.Group`), and restored first-name keys fail `TestGenerator` |
| e2#45 | P4 | Missing backup phase can hide a newer successful backup | partly | an unrecognised phase is not read and blocks the last success; an absent phase is still read as not started, as CloudNativePG writes it |
| e2#54 | P4 | CNPG can report a definite archiving failure from an unknown condition | primitive | `TestCondition`; Codex review 345 #16: the cited test covers the primitive or another path, not the site named |
| e2#63 | P4 | Policy settings conflate invalid intervals with inapplicable values | open | invalid intervals still read as not applicable |
| e4#19 | P4 | Inconsistent snapshot identities and locations inflate recovery inventory | caught | `TestKubeIdentity`; `TestEtcdUnknownLocation` (a location of an unknown scheme counts as none); `TestGenerator` duplicate items; `TestTimeValues` (a zero-time sentinel is malformed) and `TestRecoveryEvidenceIsThisIncarnations` (a location is an identity, a Backup belongs to its Cluster's incarnation; Codex review 345 #8, session 466); `TestRecoveryIdentityAndAttempts`: a failed etcd attempt leaves its recovery points, a file's identity is its node and location, and a Backup of the Cluster's creation second or of an unknown time leaves the count incomplete (Codex review 466 #1, #4) |
| e2#26 | P5 | Unread backup phases leave last success looking definitive | caught | `TestGenerator`: an unrecognised Backup phase makes the last success not read |
| e4#14 | P5 | Contradictory Job status still records a successful backup run | caught | `TestDecide` |
| e4#38 | P5 | Longhorn counts partial or stale engine modes as current health | partly | `TestLonghornHealthNeedsActiveEngineAndKnownModes`: two active engines, and an unknown mode, each make health not read; stale modes are not detected |
| e4#49 | P5 | Conflicting Job conditions can report success | caught | `TestDecide` |
| e2#24 | P6 | Follower state becomes measured cap and configuration facts | caught | `TestFlagsKeepTheirInputsState`, `TestProvisionalDoc`, `TestVerdictsKeepTheWeakestInput`: Decide, Min and Latest keep the least trustworthy state of every input compared (Codex review 345 #12, session 466) |
| e2#60 | P6 | The NATS rate query can use a follower or a different account | caught | `TestStoreAndRateNameTheirSeries` (session 466): the rate is the leader's own series (the server whose `/jsz` copy leads, `server_name`) in the account read, checked by `ScalarOf`; no agreed leader, no rate; restored by dropping the server or the account from the series asked for. `TestSeriesBoundToTheVerifiedSource`: the series must also say `is_stream_leader="true"` and carry the `server_id` that server's `/varz` and `/jsz` agreed on, and a store's reads come from one instance (Codex review 466 #2) |
| e4#24 | P6 | The database size query can switch instances between samples | caught | `TestMetricAttribution` (session 369): one evaluation time for every query, verified on each sample; the database size is the primary pod's own series, not a maximum |
| e4#36 | P6 | Follower activity is published as a measured timestamp and pause state | caught | `TestProvisionalDoc` |
| e4#43 | P6 | Database size can come from a different PostgreSQL cluster | caught | `TestMetricAttribution` (session 369): one evaluation time for every query, verified on each sample; the database size is the primary pod's own series, not a maximum |
| e2#25 | P7 | An incomplete JetStream replica roster can look fully current | caught | `TestCountOf`, `TestIndex`, `TestReplicaRosterIsTheClusters`: an index not whole answers no key, and the followers listed must be the servers read other than the leader (Codex review 345 #5, session 466); `TestRosterAgreesWithTheCopies`: a server the roster lists holds a copy in its own whole `/jsz`, and a copy the roster does not list is a conflict (Codex review 466 #5) |
| e2#28 | P7 | A partial multi-PVC read produces a measured subtotal | fixed | a claim not found adds a not-read part to the total (`pvc`); no finding-specific test |
| e2#29 | P7 | Missing TimescaleDB job statistics turn into zero failures | fixed | a job without statistics has not-applicable failures (`has_stats`); no finding-specific test |
| e2#30 | P7 | Incomplete SQL range results produce measured row rates | primitive | `Doc.One` on the time-range result (no finding-specific test) |
| e2#33 | P7 | VictoriaMetrics status failure can leave a measured series count | caught | `TestGenerator`: its oracle names what each wrong answer must invalidate (session 369); restored, the VictoriaMetrics status gate off fails it (`vm-tsdb` unknown words) |
| e2#37 | P7 | PromQL partial responses become measured values | caught | `TestVectorPartialAnswer` |
| e2#47 | P7 | PVC totals omit missing claims and duplicate lookups select the first row | fixed | as e2#28; duplicate lookups are exactly-one (`Snapshot.Volume`) |
| e2#51 | P7 | Missing JetStream fields become empty subjects and filters | open | an absent subjects list still reads as empty |
| e2#52 | P7 | A missing PVC disappears from the aggregate | fixed | as e2#28 |
| e2#55 | P7 | VictoriaMetrics series counts survive a missing success status | caught | `TestGenerator`: its oracle names what each wrong answer must invalidate (session 369); restored, the VictoriaMetrics status gate off fails it (`vm-tsdb` unknown words) |
| e2#58 | P7 | An unread oldest timestamp still yields a known row rate | caught | `TestUnreadOldestGivesNoRate`; `TestTimeValues`, `TestRecoveryEvidenceIsThisIncarnations`: zero-time sentinels are malformed, and the chunk-span rate reads only chunks of the last 30 days, not backfilled history (Codex review 345 #8, session 466) |
| e2#59 | P7 | A short JetStream replica list masks degraded replication | caught | `TestShortReplicaListIsNotATotal`, `TestIndex`, `TestReplicaRosterIsTheClusters`: an index not whole answers no key, and the followers listed must be the servers read other than the leader (Codex review 345 #5, session 466); `TestRosterAgreesWithTheCopies`: a server the roster lists holds a copy in its own whole `/jsz`, and a copy the roster does not list is a conflict (Codex review 466 #5) |
| e4#18 | P7 | A truncated replica list can report every NATS replica current | caught | `TestCountOf`, `TestIndex`, `TestReplicaRosterIsTheClusters`: an index not whole answers no key, and the followers listed must be the servers read other than the leader (Codex review 345 #5, session 466); `TestRosterAgreesWithTheCopies`: a server the roster lists holds a copy in its own whole `/jsz`, and a copy the roster does not list is a conflict (Codex review 466 #5) |
| e4#33 | P7 | A ready etcd snapshot with a missing timestamp sentinel becomes 'never' | open | the zero-time sentinel is not yet malformed |
| e4#37 | P7 | Partial NATS peer data produces measured replica totals | caught | `TestShortReplicaListIsNotATotal`, `TestIndex`, `TestReplicaRosterIsTheClusters`: an index not whole answers no key, and the followers listed must be the servers read other than the leader (Codex review 345 #5, session 466); `TestRosterAgreesWithTheCopies`: a server the roster lists holds a copy in its own whole `/jsz`, and a copy the roster does not list is a conflict (Codex review 466 #5) |
| e4#40 | P7 | Malformed optional paths become definite absence | caught | `TestOptionalWrongShapeIsNotAbsent` |
| e4#44 | P7 | Partitioned tables look empty and trigger the small-table scan | open | a partitioned parent can still trigger the small-table count |
| e4#48 | P7 | An unreconciled CNPG Cluster still yields a known latest backup | partly | an unreconciled Cluster is a read problem (`status` required; restored, `TestClusterWithoutStatus` fails; session 369: `TestFaultInjection` no longer did, because a field the code stops reading is classed optional and skipped); the last success can still come from Backup objects |
| e4#74 | P7 | An empty exact count can pass collection without a problem | primitive | `Doc.One`: a result that is not exactly one row is a shape problem (no finding-specific test) |
| e4#10 | P8 | A partition can join the scan after the SQL guard passes | caught | `TestQueryBracket` (attach, detach, replaced table, restart), `TestQueryGuardHolds`: a guard not true is refused and the catalog's oid is checked inside the guard, before the scan (Codex review 345 #2, session 466) |
| e4#13 | P8 | The SQL descendant check can race an attach operation | caught | `TestQueryBracket` (attach, detach, replaced table, restart), `TestQueryGuardHolds`: a guard not true is refused and the catalog's oid is checked inside the guard, before the scan (Codex review 345 #2, session 466) |
| e4#42 | P8 | SQL measurements can mix generations of a recreated relation | caught | `TestQueryBracket` (attach, detach, replaced table, restart), `TestQueryGuardHolds`: a guard not true is refused and the catalog's oid is checked inside the guard, before the scan (Codex review 345 #2, session 466) |
| e4#47 | P8 | The restart check misses an in-place PostgreSQL restart | caught | `TestQueryBracket` |
| e2#31 | P9 | The SQL timeout leaves collection itself unbounded | caught | `TestKubectlIsBounded` |
| e2#48 | P9 | SQL row-rate evidence does not establish the claimed seven-day window | partly | the window is bounded on both sides; the evidence the fact cites is unchanged |
| e2#49 | P9 | A stuck or oversized kubectl read can block the whole collection | caught | `TestKubectlIsBounded`: an endless body with a far deadline is stopped by the output cap (until session 369 the deadline stopped it, so the cap was untested) |
| e2#57 | P9 | The seven-day SQL count includes future rows | caught | `TestStaticCheck` rule query-one-bound, now on the rendered query: constant text and `source.Ident` pieces only, both bounds on the same column in either interval spelling; `TestStaticCheckFlagsBadCode` holds each bypass |
| e2#70 | P9 | The SQL read layer does not enforce the advertised seven-day window or scan budget | partly | `TestKubectlIsBounded`: every call has a deadline and an output cap; `TestKubectlStderrIsCapped`: stderr is kept to 64 KiB; `TestQueryGuardHolds`: every statement runs under `statement_timeout`. Open: the seven-day window is not enforced by the server (Codex review 345 #13) |
| e2#65 | P10 | Integer decoding loses precision before checking it | caught | `TestIntExact`; `TestCountsReadExactly`: a count or size is read from the number's own text, never through a float, and 2^53 is refused (Codex review 345 #10, session 466); `TestWholeNumbersFromTheWireText`: a metric sample's count is whole only when its text is, and numeric text is bounded before it is expanded (Codex review 466 #6, #7) |
| e2#78 | P10 | Alert coverage ignores subsequent YAML documents | caught | `TestStreamsReadWhatIsDeployed` (session 369; session 466): every YAML document of every file Helm renders is read, and a rule kind must be a VMRule of `operator.victoriametrics.com/v1beta1`; a rendered `List` is expanded and the render has the rule CRDs' API versions, as Argo CD's does (Codex review 466 #3). Open: the chart's dependency `victoria-metrics-k8s-stack` is not vendored, so its default rules are not rendered |
| e2#79 | P10 | Coverage manually reparses regular-expression matchers | caught | `TestStreamsReadWhatIsDeployed` (session 369): a matcher's names come from the regex parse tree, so `(?:A\|B)` and factored alternations are listed; repeats and case folding are not |
| e2#80 | P10 | Numeric values accept invalid counts and sizes as measured | caught | `TestReadingsAreWellFormed`; `TestCountsReadExactly`: a count or size is read from the number's own text, never through a float, and 2^53 is refused (Codex review 345 #10, session 466); `TestWholeNumbersFromTheWireText`: a metric sample's count is whole only when its text is, and numeric text is bounded before it is expanded (Codex review 466 #6, #7) |
| e2#82 | P10 | Guarded SQL reads still parse psql output framing by hand | caught | `TestQueryReadsAJSONStream`; psql's answer is read as a stream of JSON values, never split by hand (Codex review 345 #11's grammar note concerns the word sets, closed in session 466) |
| e2#83 | P10 | Raw remote duration and cron strings pass through pattern-based word sets | caught | `TestCanonicalWords`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466) |
| e2#84 | P10 | The SQL adapter still hand-parses psql output framing | caught | `TestQueryReadsAJSONStream`; psql's answer is read as a stream of JSON values, never split by hand (Codex review 345 #11's grammar note concerns the word sets, closed in session 466) |
| e2#85 | P10 | Catalog seconds lose precision before drift comparison | caught | `TestLoadCatalog`: seconds are kept as PostgreSQL computed them (the catalog query no longer casts to bigint) |
| e2#88 | P10 | The quantity reader implements only a subset of the Kubernetes grammar | caught | `TestParseQuantity`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466) |
| e2#90 | P10 | CI rounds policy seconds that live collection keeps fractional | partly | the CI catalog query now uses the live read's JSON type rule and unrounded seconds; no local test runs that SQL (the database test in CI diffs its output against the committed catalog) |
| e2#92 | P10 | SQL output still uses hand-parsed line framing | caught | `TestQueryReadsAJSONStream`; psql's answer is read as a stream of JSON values, never split by hand (Codex review 345 #11's grammar note concerns the word sets, closed in session 466) |
| e2#93 | P10 | The catalog and formatter lose duration precision | caught | `TestLoadCatalog` (fractional seconds kept); `TestDriftBySetting`: when the report rounds either duration, the exact seconds follow |
| e4#20 | P10 | Regex-shaped cluster strings are persisted as fixed words | partly | `TestCanonicalWords`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466). Open: PostgreSQL `interval` text is still matched by a pattern |
| e4#32 | P10 | A character pattern can publish malformed cluster text as a schedule | caught | `TestCanonicalWords`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466) |
| e4#46 | P10 | Regex substitution changes the alert expressions being checked | caught | `TestStreamsReadWhatIsDeployed` (session 466): the expressions read are the ones Helm's own engine renders from the chart, as ArgoCD renders it (369e10#1); restored by reading the template text instead |
| e4#54 | P10 | Pattern-backed word sets publish raw cluster text | partly | `TestCanonicalWords`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466). Open: PostgreSQL `interval` text is still matched by a pattern |
| e4#61 | P10 | Creation-age policies lose their defining setting in drift reports | caught | `TestDriftBySetting`, `TestLoadCatalog`: the catalog names the setting that defines each policy, and drift compares that setting; a job defined by the other one is drift |
| e4#70 | P10 | Retention and schedule facts preserve raw cluster text through pattern-backed words | partly | `TestCanonicalWords`; the owners' parsers replace the ports: `resource.ParseQuantity`, robfig/cron `ParseStandard` with Kubernetes' TZ refusal, and VictoriaMetrics v1.138.0's `RetentionDuration.Set` over metricsql, tested against the owners' cases in `TestParseQuantity` and `TestCanonicalWords` (Codex review 345 #11, session 466). Open: PostgreSQL `interval` text is still matched by a pattern |
| e4#71 | P10 | Ambiguous schema catalogs silently replace the policy baseline | caught | `TestLoadCatalog`: one document with unique keys, seconds present (null when not an interval), one policy of a kind per table |
| e2#73 | P11 | Sealing accepts valid values in incompatible fields and the report panics | open | P11 (seal by field) was not built: split after P10, as agreed |
| e2#74 | P11 | An invalid list can be published as a known empty list | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#16 | P11 | Offline validation accepts conflicting JSON and invalid field types | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#21 | P11 | The offline seal accepts measurements declared for a different stream | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#25 | P11 | The offline seal authorizes NATS names across unrelated streams | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#26 | P11 | Snapshot fields can bypass their allowlists by declaring a different type | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#27 | P11 | Sealing a damaged list can create a known result | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#51 | P11 | Offline snapshots bypass duplicate-key rejection | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#52 | P11 | Snapshot sealing accepts valid values in the wrong fields | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#53 | P11 | A stream can borrow another stream’s name declarations during offline sealing | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#64 | P11 | Internal relation names bypass the declaration check | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#68 | P11 | A redacted list can yield a definitive claim verdict | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#72 | P11 | Job procedure declarations ignore the schema when naming routines | open | P11 (seal by field) was not built: split after P10, as agreed |
| e4#75 | P11 | Declared mixed-case SQL identifiers are still withheld | open | P11 (seal by field) was not built: split after P10, as agreed |
| e2#67 | P12 | An unrelated withheld stream can hide a vanished stream | open | report and check scope wording was not built |
| e4#7 | P12 | Excluded tenant workloads reach both committed artifacts | caught | `TestLogScope` (session 369): the log query asks only for the register's namespaces, an answer holding another is refused, and a workload is named only if declared and running in scope; `TestNamesN` |
| e4#11 | P12 | VictoriaLogs publishes workloads outside the register’s tenant scope | caught | `TestLogScope` (session 369): the log query asks only for the register's namespaces, an answer holding another is refused, and a workload is named only if declared and running in scope; `TestNamesN` |
| e4#22 | P12 | The log workload breakdown crosses the register's namespace boundary | caught | `TestLogScope` (session 369): the log query asks only for the register's namespaces, an answer holding another is refused, and a workload is named only if declared and running in scope; `TestNamesN` |
| e4#77 | P12 | The volume table describes a scoped inventory as cluster-wide | open | report and check scope wording was not built |
| e6#1 | P12 | Inventory exclusions can leave undeclared live objects invisible to check | open | report and check scope wording was not built |
| e6#3 | P12 | The log workload inventory publishes names and activity from other tenants | caught | `TestLogScope` (session 369): the log query asks only for the register's namespaces, an answer holding another is refused, and a workload is named only if declared and running in scope; `TestNamesN` |
| e2#35 | P13 | A linear capacity projection is recorded as measured | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#42 | P13 | Changed EVENTS filters disappear from the contradiction list | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#43 | P13 | Claim validation accepts assertions that cannot be evaluated | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#44 | P13 | At-cap language asserts the wrong loss behavior | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#61 | P13 | At-cap text assumes old messages are discarded | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#62 | P13 | Claim verdicts can certify stale or provisional facts | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#71 | P13 | Claim comparisons can call follower counts cluster contradictions | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#72 | P13 | A failed snapshot read overwrites the existing report | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#75 | P13 | Duplicate or unread job state can masquerade as settled policy | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#76 | P13 | The cap summary hides unknown projections | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#77 | P13 | Contract names bypass claimed rendering and can change report structure | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#81 | P13 | The option storage estimate extrapolates from one historical chunk | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#86 | P13 | Contract identity text bypasses the claimed rendering boundary | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#89 | P13 | Claim validation accepts assertions the comparator misclassifies | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#31 | P13 | The SCHWAB_TOKENS subject claim misses undeclared replacements | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#58 | P13 | A known unlimited stream age never contradicts a finite claim | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#59 | P13 | An undeclared live filter hides a real claim contradiction | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#60 | P13 | Policy drift picks an arbitrary job when active jobs conflict | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#62 | P13 | The cap list can say None when projections are unread | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#65 | P13 | The VictoriaTraces disk flag can hide the tighter PVC limit | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#66 | P13 | Claim validation accepts an unlimited value that cannot match | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#69 | P13 | An unlimited max-age claim can never match the API's unlimited value | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e4#76 | P13 | The report leaves factual contract prose outside its claims label | open | P13 (claims and the report) was not built: split after P10, as agreed |
| e2#91 | P14 | The fault oracle passes reads that leave invalidated measurements unchanged | caught | `TestGenerator` with committed per-fault expectations (`testdata/generator.json`) and a principle check that compares whole payloads by row identity; `TestBrokenCollectors` applies first-row-wins and the status gate off and requires the generator to fail on each |
