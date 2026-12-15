package collect

import (
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"testing"
)

// The test set (review-test-set.md) credits a test with a finding only
// after the test fails with the finding's defect restored at the site the
// finding names. Each entry below is that restoration; TestRestoredDefects
// runs them all (DATA_REGISTER_RESTORE=1, a few minutes) and prints, per
// finding, whether its cited tests fail, and when they do not, whether any
// test of the module does.

type cited struct {
	ids  []string // findings this restoration stands for
	what string   // the defect, in a few words
	restoration
}

const (
	pSource  = "internal/source"
	pValue   = "internal/value"
	pCollect = "internal/collect"
	pInv     = "internal/inventory"
	pReport  = "internal/report"
)

func one(file, old, new string) []srcEdit { return []srcEdit{{file, old, new}} }

var restoredDefects = []cited{
	// ---- P1 identity
	{[]string{"e2#38"}, "a vector sample without its metric object", restoration{pkg: pSource, run: "^TestVectorSampleNeedsMetric$",
		edits: one("internal/source/decoders.go", "\t\tr.At(\"metric\")\n", "")}},
	{[]string{"e2#39"}, "an unkeyable sample skipped, the others kept", restoration{pkg: pSource, run: "^TestKeyedMissingLabelIsShape$",
		edits: one("internal/source/decoders.go", "\t\t\tv.bad(Shape)\n\t\t\treturn nil\n", "\t\t\tcontinue\n")}},
	{[]string{"e4#29", "e4#55"}, "two objects with one name accepted", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", "\t\tcase keys[o.ns+\"/\"+o.name]:\n\t\t\treturn \"two objects with one name\"\n", "")}},
	{[]string{"e4#29"}, "two objects with one uid accepted", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", "\t\tcase uids[o.uid]:\n\t\t\treturn \"two objects with one uid\"\n", "")}},
	{[]string{"e4#30"}, "an empty server_id accepted", restoration{pkg: pSource, run: "^TestNATSIdentity$",
		edits: one("internal/source/ident.go", "if !ok1 || !ok2 || vid == \"\" {", "if !ok1 || !ok2 {")}},
	{[]string{"e4#34"}, "the endpoint answering as another server accepted", restoration{pkg: pSource, run: "^TestNATSIdentity$",
		edits: one("internal/source/ident.go", "\tif name != server {", "\tif false && name != server {")}},
	{[]string{"e4#34"}, "/jsz describing another account accepted", restoration{pkg: pSource, run: "^TestNATSIdentity$",
		edits: one("internal/source/ident.go", `if n, ok := accts[0].str("name"); !ok || n != acc {`, `if n, ok := accts[0].str("name"); !ok && n != acc {`)}},
	// ---- P2 binding and ownership
	{[]string{"e4#15"}, "a controller reference compared by kind and name, not uid", restoration{pkg: pSource, run: "^TestControlledBy$",
		edits: one("internal/source/ident.go", "\tif r.UID != o.uid {\n\t\treturn value.Bool(false)\n\t}", "\tif r.Kind != o.kind || r.Name != o.name {\n\t\treturn value.Bool(false)\n\t}\n\tif r.UID != o.uid {\n\t\treturn value.Bool(true)\n\t}")}},
	{[]string{"e4#15"}, "a controller reference without a uid accepted", restoration{pkg: pSource, run: "^TestControlledBy$",
		edits: one("internal/source/ident.go", `if !ok1 || !ok2 || !ok3 || r.Kind == "" || r.Name == "" || r.UID == "" {`, `if !ok1 || !ok2 || r.Kind == "" || r.Name == "" || ok3 != ok3 {`)}},
	{[]string{"e4#73"}, "a claim's owner taken from the first pod listed", restoration{pkg: pCollect, run: "^TestClaimOwnerNeedsAgreement$",
		edits: one("internal/collect/inventory.go", "c.inv.owners[cl] = agreeOwners(os)", "c.inv.owners[cl] = os[0].name")}},
	// ---- P3 exactly one
	{[]string{"e2#32", "e2#64", "e4#45"}, "a repeated or derived key resolved by overwrite", restoration{pkg: pSource, run: "^TestKeyedByDerivedCollision$",
		edits: one("internal/source/decoders.go", "\t\tif _, seen := out[k]; seen || dup[k] {\n\t\t\tv.bad(Ambiguous)\n\t\t\tdup[k] = true\n\t\t\tdelete(out, k)\n\t\t\tcontinue\n\t\t}\n", "\t\t_ = dup\n")}},
	{[]string{"e4#63"}, "a node's first InternalIP taken", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/source/read.go", "\ta, l := x.Get(\"InternalIP\")\n", "\tvar a *Doc\n\tl := value.Absent\n\tfor _, ad := range n.OptItems(\"status.addresses\") {\n\t\tif t, _ := ad.str(\"type\"); t == \"InternalIP\" && a == nil {\n\t\t\ta, l = ad, value.Found\n\t\t}\n\t}\n\t_ = x\n")}},
	{[]string{"e2#40", "e4#41"}, "a series exposed twice summed", restoration{pkg: pSource, run: "^TestExpositionDuplicates$",
		edits: one("internal/source/decoders.go", "\t\t\tif seen[k] {\n", "\t\t\tif false {\n")}},
	{[]string{"e2#41", "e4#41"}, "a flag label taken from the first of several samples", restoration{pkg: pSource, run: "^TestExpositionDuplicates$",
		edits: one("internal/source/decoders.go", "\tif len(hits) != 1 {\n\t\treturn \"\", false\n\t}\n\tfor _, l := range hits[0].Label {", "\tif len(hits) == 0 {\n\t\treturn \"\", false\n\t}\n\tfor _, l := range hits[0].Label {")}},
	{[]string{"e4#17", "e4#57"}, "first-row-wins for duplicate consumers", broken("first-row-wins for duplicate consumers")},
	{[]string{"e4#35"}, "a consumer listed twice on another copy not a conflict", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/inventory.go", "\t\t\tcase value.Ambiguous:\n\t\t\t\tkdup = true\n", "")}},
	{[]string{"e4#67"}, "two conditions of one type: the first taken", restoration{pkg: pSource, run: "^TestCondition$",
		edits: one("internal/source/ident.go", "\tcase len(hits) > 1:\n\t\treturn value.Unread(value.Flag, value.Conflict)\n", "")}},
	{[]string{"e4#55"}, "two etcd snapshot objects with one name accepted", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", "\t\tcase keys[o.ns+\"/\"+o.name]:\n\t\t\treturn \"two objects with one name\"\n", "")}},
	// ---- P4, P5 closed words and verdicts
	{[]string{"e2#26", "e2#45"}, "an unrecognised Backup phase does not block the last success", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/recipes.go", "\t\t\tif ph.State == value.NotRead {\n", "\t\t\tif false {\n")}},
	{[]string{"e4#19"}, "any location text a recovery location", restoration{pkg: pCollect, run: "^TestEtcdUnknownLocation$",
		edits: one("internal/source/read.go", "\treturn d.state(value.UnreadWord(\"snapshot.location\", value.Unrecognised))\n}", "\treturn d.state(value.W(\"snapshot.location\", \"local\"))\n}")}},
	{[]string{"e4#14", "e4#49"}, "two proven verdicts: the first taken", restoration{pkg: pValue, run: "^TestDecide$",
		edits: one("internal/value/logic.go", "\tcase len(proven) > 1:\n\t\treturn UnreadWord(set, Conflict)\n", "\tcase len(proven) > 1:\n\t\treturn keep(W(set, proven[0].Word), proven[0].When)\n")}},
	{[]string{"e4#38"}, "the first of several active engines taken", restoration{pkg: pCollect, run: "^TestLonghornHealthNeedsActiveEngineAndKnownModes$",
		edits: one("internal/collect/inventory.go", `engines = source.IndexBy(active, whole, source.ByField("spec.volumeName"))`, `engines = source.IndexBy(firstWinsBy(active, "spec.volumeName"), whole, source.ByField("spec.volumeName"))`),
		add:   firstWinsFile}},
	{[]string{"e4#38"}, "an unknown replica mode skipped, the known ones counted", restoration{pkg: pCollect, run: "^TestLonghornHealthNeedsActiveEngineAndKnownModes$",
		edits: one("internal/collect/inventory.go", "\t\trw, wo = append(rw, value.Is(m, \"RW\")), append(wo, value.Is(m, \"WO\"))\n", "\t\tif m.Known() {\n\t\t\trw, wo = append(rw, value.Is(m, \"RW\")), append(wo, value.Is(m, \"WO\"))\n\t\t}\n")}},
	// ---- P6 provenance
	{[]string{"e2#24", "e4#36"}, "a follower's document read as measured", restoration{pkg: pSource, run: "^TestProvisionalDoc$",
		edits: one("internal/source/doc.go", "\tif d != nil && d.prov {\n\t\treturn value.As(v, value.Provisional, value.Follower)\n\t}\n", "")}},
	// ---- P7 not read is not absent
	{[]string{"e2#25", "e4#18"}, "a list shorter than its declared size counted", restoration{pkg: pValue, run: "^TestCountOf$",
		edits: one("internal/value/logic.go", "\tcase declared >= 0 && int64(n) != declared:\n\t\treturn Unread(Count, Conflict)\n", "")}},
	{[]string{"e2#59", "e4#37"}, "the configured replicas taken as the total", restoration{pkg: pCollect, run: "^TestShortReplicaListIsNotATotal$",
		edits: one("internal/collect/inventory.go", "st.ReplicasTotal = value.Agree(value.Count, value.Sum(value.Count, followers, value.Of(value.Count, 1)), replicas)", "st.ReplicasTotal = replicas")}},
	{[]string{"e2#33", "e2#55"}, "the VictoriaMetrics status gate off", broken("the VictoriaMetrics status gate off")},
	{[]string{"e2#37"}, "PromQL warnings accepted", restoration{pkg: pSource, run: "^TestVectorPartialAnswer$",
		edits: one("internal/source/decoders.go", "\tif ws := d.OptItems(\"warnings\"); len(ws) > 0 {", "\tif ws := d.OptItems(\"warnings\"); len(ws) < 0 {")}},
	{[]string{"e2#37"}, "VictoriaMetrics isPartial accepted", restoration{pkg: pSource, run: "^TestVectorPartialAnswer$",
		edits: one("internal/source/decoders.go", "\tif partial, _ := d.optBool(\"isPartial\"); partial {", "\tif partial, _ := d.optBool(\"isPartial\"); partial && false {")}},
	{[]string{"e2#58"}, "an unread oldest row gives a 7-day rate", restoration{pkg: pCollect, run: "^TestUnreadOldestGivesNoRate$",
		edits: one("internal/collect/recipes.go", "\t} else if !ok && d.Oldest.State != value.NotApplicable {", "\t} else if false {")}},
	{[]string{"e4#40"}, "a wrong shape on the way to an optional field read as absent", restoration{pkg: pSource, run: "^TestOptionalWrongShapeIsNotAbsent$",
		edits: one("internal/source/doc.go", "\tif bad {\n\t\td.fail(full, \"not an object on the way\")\n\t}\n", "")}},
	{[]string{"e4#48"}, "a Cluster without status answers", restoration{pkg: pCollect, run: "^TestClusterWithoutStatus$",
		edits: one("internal/collect/recipes.go", "\tcl.At(\"status\") // a Cluster the operator has not reconciled is no answer\n", "")}},
	// ---- P8 one moment
	{[]string{"e4#47"}, "another server process than the first read's accepted", restoration{pkg: pSource, run: "^TestQueryBracket$",
		edits: one("internal/source/sql.go", "\tcase f.server != server:\n", "\tcase false:\n")}},
	{[]string{"e4#10", "e4#13", "e4#42"}, "tokens differing before and after the read accepted", restoration{pkg: pSource, run: "^TestQueryBracket$",
		edits: one("internal/source/sql.go", "\tif before != after {\n", "\tif false && before != after {\n")}},
	// ---- P9 bounded
	{[]string{"e2#31", "e2#49", "e2#70"}, "no deadline on a kubectl call", restoration{pkg: pSource, run: "^TestKubectlIsBounded$",
		edits: one("internal/source/source.go", "ctx, cancel := context.WithTimeout(context.Background(), timeout)", "ctx, cancel := context.WithCancel(context.Background())\n\t_ = timeout")}},
	{[]string{"e2#49", "e2#70"}, "no cap on a kubectl call's output", restoration{pkg: pSource, run: "^TestKubectlIsBounded$",
		edits: one("internal/source/source.go", "stdout := &capped{max: max}", "stdout := &capped{max: 1 << 62}")}},
	{[]string{"e2#57", "e2#48"}, "the 7-day count without an upper bound", restoration{pkg: pCollect, run: "^TestStaticCheck$",
		edits: one("internal/collect/recipes.go", "where %[2]s > now() - interval '7 days' and %[2]s <= now()) as last7,", "where %[2]s > now() - interval '7 days' and %[2]s is not null) as last7,")}},
	// ---- P10 the owner's grammar
	{[]string{"e2#65"}, "an integer parsed through float64", restoration{pkg: pSource, run: "^TestIntExact$",
		edits: one("internal/source/doc.go", "\t\treturn 0, false\n\t}\n\ti, err := strconv.ParseInt(string(n), 10, 64)\n", "\t\treturn 0, false\n\t}\n\tf, err := strconv.ParseFloat(string(n), 64)\n\ti := int64(f)\n")}},
	{[]string{"e2#80"}, "a negative, fractional or oversized count accepted", restoration{pkg: pValue, run: "^TestReadingsAreWellFormed$",
		edits: one("internal/value/value.go", "\tif (k == Count || k == Bytes) && (v < 0 || v != math.Trunc(v) || v >= MaxExact) {", "\tif false {\n\t\t_ = math.Trunc\n")}},
	{[]string{"e2#82", "e2#84", "e2#92"}, "psql output split by lines", restoration{pkg: pSource, run: "^TestQueryReadsAJSONStream$",
		edits: one("internal/source/sql.go", "\tdec := json.NewDecoder(bytes.NewReader(b))\n", "\tvar lines [][]byte\n\tfor _, l := range bytes.Split(bytes.TrimSpace(b), []byte(\"\\n\")) {\n\t\tlines = append(lines, l)\n\t}\n\tif len(lines) > 0 {\n\t\treturn lines, true\n\t}\n\tdec := json.NewDecoder(bytes.NewReader(b))\n")}},
	{[]string{"e2#83", "e4#20", "e4#32", "e4#54", "e4#70"}, "a cron schedule kept as raw text", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", "\tif _, err := cron.ParseStandard(s); err != nil {\n\t\treturn \"\", false\n\t}\n\treturn strings.Join(strings.Fields(s), \" \"), true\n", "\t_, _ = cron.ParseStandard(s)\n\treturn s, true\n")}},
	{[]string{"e2#83", "e4#20", "e4#54", "e4#70"}, "a duration flag kept as raw text", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", "\tif value == \"\" || len(value) > 100 {\n\t\treturn \"\", false\n\t}\n", "\tif value == \"\" || len(value) > 100 {\n\t\treturn \"\", false\n\t}\n\tif true {\n\t\treturn value, true\n\t}\n")}},
	{[]string{"e2#88"}, "quantities without an exponent", restoration{pkg: pSource, run: "^TestParseQuantity$",
		edits: one("internal/source/doc.go", "\tq, err := resource.ParseQuantity(s)\n", "\tif strings.ContainsAny(s, \"eE\") {\n\t\treturn 0, false\n\t}\n\tq, err := resource.ParseQuantity(s)\n")}},
	// ---- P12 scope
	{[]string{"e4#3", "e4#7", "e4#11", "e4#22", "e6#3"}, "an undeclared workload named", restoration{pkg: pValue, run: "^TestNamesN$",
		edits: one("internal/value/names.go", "\tcase NNode, NOwner, NServer, NStorageClass, NVolume, NWorkload:", "\tcase NWorkload:\n\t\treturn true\n\tcase NNode, NOwner, NServer, NStorageClass, NVolume:")}},
	// ---- this session's fixes (phase 1h)
	{[]string{"1h:images"}, "images keyed by their first name", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/inventory.go", "groups, whole := source.Group(imgs, n.OK(), source.Aliases(\"names\"))", "groups, whole := source.Group(imgs, n.OK(), func(d *source.Doc) ([]string, bool) { ks, ok := source.Aliases(\"names\")(d); return ks[:min(1, len(ks))], ok })")}},
	{[]string{"1h:bound-pv"}, "a claim naming a PV the list lacks read as unbound", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/source/ident.go", "\tcase value.Absent:\n\t\t// the claim names a volume the list does not hold: the claim and\n\t\t// the list disagree, which is not a claim with no volume\n\t\treturn nil, value.Incomplete\n", "")}},
	{[]string{"1h:replicas"}, "replica counts not applicable under a conflict", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/inventory.go", "\tcase conflict:\n\t\tst.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Conflict), value.Unread(value.Count, value.Conflict)\n", "\tcase conflict:\n\t\tst.ReplicasCurrent, st.ReplicasTotal = value.NA(value.Count, \"\"), value.NA(value.Count, \"\")\n")}},
	{[]string{"1h:longhorn-node"}, "Longhorn disk metrics for a node Longhorn's list lacks", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/inventory.go", "\t\t\t\tcase hasCap || hasUse:\n", "\t\t\t\tcase false && (hasCap || hasUse):\n")}},
	{[]string{"1h:absent-na"}, "catalog rows absent read as no estimate", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: one("internal/collect/inventory.go", `est := r.NumOrNull("rows", value.Count, value.NA(value.Count, ""))`, `est := r.OptNum("rows", value.Count, value.NA(value.Count, ""))`)}},
	{[]string{"1h:absent-na"}, "an empty exposition read as nothing exposed", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: one("internal/source/decoders.go", "\tif len(fam) == 0 {\n", "\tif false {\n")}},
	{[]string{"1h:absent-na"}, "an unkeyable vector read as no series", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: one("internal/source/decoders.go", "\t\t\tv.bad(Shape)\n\t\t\treturn nil\n", "\t\t\tv.bad(Shape)\n\t\t\treturn map[string]vsample{}\n")}},
	// ---- P10 inventory side (session 369)
	{[]string{"e2#78"}, "only a rule file's first YAML document read", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tfor i := 0; ; i++ {\n", "\tfor i := 0; i < 1; i++ {\n")}},
	{[]string{"e4#46", "369e10#1"}, "the template read, not what Helm renders", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\trendered, err := engine.Render(c, vals)\n", "\trendered, err := map[string]string{}, error(nil)\n\tfor _, tp := range c.Templates {\n\t\trendered[c.Name()+\"/\"+tp.Name] = string(tp.Data)\n\t}\n\t_, _ = engine.Render, vals\n")}},
	{[]string{"369e10#1"}, "a rule file outside the charts read left out", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tif err := ruleFilesInCharts(root); err != nil {\n", "\tif err := ruleFilesInCharts(root); false && err != nil {\n")}},
	{[]string{"369e10#1"}, "a rule kind read without its API group", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if doc.Kind != \"VMRule\" || doc.APIVersion != vmruleAPI {", "if doc.Kind != \"VMRule\" {")}},
	{[]string{"e2#79"}, "a matcher split by hand on |", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tnames, ok := finite(t.Simplify())\n", "\tnames, ok := strings.Split(strings.TrimSuffix(strings.TrimPrefix(re, \"(\"), \")\"), \"|\"), t != nil\n")}},
	{[]string{"e2#85", "e2#93"}, "catalog seconds rounded", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\treturn &f, nil\n", "\tf = math.Round(f)\n\treturn &f, nil\n")}},
	{[]string{"e2#93"}, "a drift line that rounds both durations alike", restoration{pkg: pReport, run: "^TestDriftBySetting$",
		edits: one("internal/report/report.go", "\tif g == value.Format(want) || value.Rounds(got.F()) || value.Rounds(want.F()) {\n", "\tif g == value.Format(want) {\n")}},
	{[]string{"e4#61"}, "drift compared by a fixed data-age key", restoration{pkg: pReport, run: "^TestDriftBySetting$",
		edits: one("internal/report/report.go", "\t\tkey := d.Setting\n", "\t\tkey := map[string]string{\"retention\": \"drop_after\", \"compression\": \"compress_after\"}[d.Policy]\n")}},
	{[]string{"e4#61"}, "a catalog policy without its setting", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\t\tif !slices.Contains(settings[p.Policy], p.Setting) {\n", "\t\tif false {\n")}},
	{[]string{"e4#71"}, "repeated keys and a trailing document accepted", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\tif err := oneDocument(b, catalogKeys); err != nil {\n", "\tif err := oneDocument(b, catalogKeys); false && err != nil {\n")}},
	{[]string{"e4#71"}, "a missing seconds field read as null", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: []srcEdit{{"internal/inventory/inventory.go", "\t\tif len(p.Seconds) == 0 {\n", "\t\tif false {\n"},
			{"internal/inventory/inventory.go", "\tif string(p.Seconds) == \"null\" {\n", "\tif string(p.Seconds) == \"null\" || len(p.Seconds) == 0 {\n"}}}},
	{[]string{"e4#71"}, "two policies of one kind on one table accepted", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\t\tif pols[k] {\n", "\t\tif false {\n")}},
	// ---- P12 log scope (session 369, Codex review 345 #9)
	{[]string{"e4#3", "e4#7", "e4#11", "e4#22", "e6#3"}, "the log query not filtered to the register's namespaces", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "`_time:1d namespace:in(%s) | stats", "`_time:1d %.0s| stats")}},
	{[]string{"e4#3", "e4#7", "e4#11", "e4#22", "e6#3"}, "a line from another namespace counted", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "\t\tif ns, _, _ := strings.Cut(k, \"/\"); !inScope[ns] {\n", "\t\tif ns, _, _ := strings.Cut(k, \"/\"); false && !inScope[ns] {\n")}},
	{[]string{"e4#3", "e4#7", "e4#11", "e4#22", "e6#3"}, "a declared workload named without running", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "\t\tif !onlyReadyOwner(c.inv.running[k]) {\n", "\t\tif false && !onlyReadyOwner(c.inv.running[k]) {\n")}},
	// ---- P6 metric attribution (session 369, Codex review 345 #3)
	{[]string{"e4#24", "e4#43"}, "each query evaluated at its own time", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/source/source.go", "\tif f.At != 0 {\n\t\tq += \"&time=\"", "\tif false {\n\t\tq += \"&time=\"")}},
	{[]string{"e4#24", "e4#43"}, "a sample evaluated at another time accepted", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/source/decoders.go", "\t\t} else if f.At != 0 && r.Cmp(big.NewRat(f.At, 1)) != 0 {\n", "\t\t} else if false && r.Cmp(big.NewRat(f.At, 1)) != 0 {\n")}},
	{[]string{"e4#24", "e4#43"}, "the database size a maximum across instances", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: []srcEdit{{"internal/collect/inventory.go", "c.src.PromQL(\"promql:database-size\", c.Cfg.VMBase, sel)", "c.src.PromQL(\"promql:database-size\", c.Cfg.VMBase, \"max(\"+sel+\")\")"},
			{"internal/collect/inventory.go", ",pod=%q}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace, c.Cfg.DB.Pod)", "}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace)"}}}},
	{[]string{"e2#66", "e4#39"}, "a recreated claim's growth from its predecessor's samples", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "\t\t\tcase age < days:\n", "\t\t\tcase false && age < days:\n")}},
	{[]string{"e4#63"}, "node filesystems a maximum by address", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "`node_filesystem_size_bytes{mountpoint=\"/\"}`", "`max by (instance) (node_filesystem_size_bytes{mountpoint=\"/\"})`")}},
	{[]string{"e4#63"}, "two nodes with one address both joined", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "\t\tif al == value.Found && byAddr[addr] > 1 {\n", "\t\tif false {\n")}},
	// ---- Codex review 369 (session 369)
	{[]string{"369#1"}, "the database accepts any singleton", restoration{pkg: pCollect, run: "^TestDatabaseSeriesIsTheOneAsked$",
		edits: one("internal/collect/inventory.go", "db.Bytes = now.ScalarOf(value.Bytes, asked)", "db.Bytes = now.ScalarOf(value.Bytes, map[string]string{\"datname\": \"\"})")}},
	{[]string{"369#2"}, "a Running pod's containers all running", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/inventory.go", "\t\t\t\t\tif f.Known() && !f.True() {\n\t\t\t\t\t\tcontinue // confirmed not ready: not running it now\n\t\t\t\t\t}\n\t\t\t\t\tready = f.True()\n", "\t\t\t\t\tready = true\n\t\t\t\t\t_ = f\n")}},
	{[]string{"369#2"}, "a container name any owner runs is named", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "if !onlyReadyOwner(c.inv.running[k]) {", "if len(c.inv.running[k]) == 0 {")}},
	{[]string{"369#2"}, "rows without a key dropped before the scope check", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "\tif !byWorkload.Whole() {\n\t\tproblem(d, \"logsql:top-workloads\", source.Shape)", "\tif false && !byWorkload.Whole() {\n\t\tproblem(d, \"logsql:top-workloads\", source.Shape)")}},
	{[]string{"369#9"}, "the largest metric's name optional and a nameless row published", restoration{pkg: pCollect, run: "^TestLargestMetricNeedsItsName$",
		edits: []srcEdit{{"internal/source/read.go", "\ts, ok := d.str(path)\n\tif ok && s == \"\" {", "\ts, ok := d.optStr(path)\n\tif ok && s == \"\" {"},
			{"internal/collect/recipes.go", "\t\tcase !named:\n", "\t\tcase false && !named:\n"},
			{"internal/collect/recipes.go", "\t\tcase !identified:\n", "\t\tcase false && !identified:\n"}}}},
	{[]string{"369#5"}, "a rule without an expression read", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if strings.TrimSpace(r.Expr) == \"\" || (r.Alert == \"\") == (r.Record == \"\") {", "if false {")}},
	{[]string{"369#6"}, "catalog keys matched without regard to case", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\t\t\t\tif !keys[ks] {\n", "\t\t\t\tif !keys[strings.ToLower(ks)] {\n")}},
	{[]string{"369#6"}, "an unstated schedule read as paused", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: []srcEdit{{"internal/inventory/inventory.go", "\t\tif p.Scheduled == nil {\n", "\t\tif false {\n"},
			{"internal/inventory/inventory.go", "\t\tif *p.Scheduled {\n", "\t\tif p.Scheduled != nil && *p.Scheduled {\n"}}}},
	{[]string{"369#6"}, "a live job with both defining settings read", restoration{pkg: pCollect, run: "^TestPolicyWithTwoDefiningSettings$",
		edits: one("internal/collect/inventory.go", "\t\tdefault:\n\t\t\tfor _, k := range present {\n\t\t\t\tj.Settings[k] = value.Unread(value.Seconds, value.Conflict)\n\t\t\t}\n", "\t\tdefault:\n")}},
	// ---- Codex review 369 entry 4 (session 369)
	{[]string{"369e4#2"}, "another policy's defining key ignored", restoration{pkg: pCollect, run: "^TestPolicyKeysOneRule$",
		edits: one("internal/collect/inventory.go", "if _, l := set.Get(k); !own[k] && l != value.Absent {", "if _, l := set.Get(k); false && !own[k] && l != value.Absent {")}},
	{[]string{"369e4#2"}, "a repeated defining key counted as absent", restoration{pkg: pCollect, run: "^TestPolicyKeysOneRule$",
		edits: one("internal/collect/inventory.go", "\t\t\tif _, l := set.Get(k); l != value.Absent {\n\t\t\t\tpresent = append(present, k)", "\t\t\tif _, l := set.Get(k); l == value.Found {\n\t\t\t\tpresent = append(present, k)")}},
	{[]string{"369e4#3"}, "empty or separator-holding key parts joined", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/source/ident.go", "if !ok || s == \"\" || strings.Contains(s, \"/\") {", "if !ok {")}},
	{[]string{"369e4#4"}, "readiness not read counted as not running", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/collect/inventory.go", "\t\t\t\tif l == value.Found && !unsure {\n", "\t\t\t\tif l != value.Found || unsure {\n\t\t\t\t\tcontinue\n\t\t\t\t}\n\t\t\t\tif true {\n")}},
	{[]string{"369e4#5"}, "a conflicting log row left out of the total", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/collect/recipes.go", "\t\t\tother = append(other, value.Unread(value.Count, value.Conflict))\n", "")}},
	{[]string{"369e4#5"}, "the first metric row taken as the largest", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/collect/recipes.go", "case largest.Known() && n.F() > largest.F():", "case false && largest.Known() && n.F() > largest.F():")}},
	// ---- phase 1m item 2 (session 466): each scalar names its series
	{[]string{"e2#60", "1m:rate-leader"}, "the rate read from any server's series", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `"account": natsAccount, "server_name": srv, "server_id": sid, "is_stream_leader": "true"})`, `"account": natsAccount})`)}},
	{[]string{"e2#60", "1m:rate-account"}, "the rate read from any account's series", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `map[string]string{"stream_name": name, "account": natsAccount, "server_name": srv, "server_id": sid, "is_stream_leader": "true"}`, `map[string]string{"stream_name": name, "server_name": srv, "server_id": sid, "is_stream_leader": "true"}`)}},
	{[]string{"1m:rate-max"}, "the rate a maximum over servers", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", "fmt.Sprintf(`increase(nats_stream_last_seq{stream_name=%q,account=%q,server_name=%q,server_id=%q,is_stream_leader=\"true\"}[1d])`, name, natsAccount, srv, sid)", "fmt.Sprintf(`max(increase(nats_stream_last_seq{stream_name=%q}[1d]))`+`%.0s%.0s%.0s`, name, natsAccount, srv, sid)")}},
	{[]string{"1m:store-job"}, "a store's aggregate of any job", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `v.PinnedAggregateOf(k, map[string]string{"job": job, "instance": ""}, c.pin(job))`, `v.PinnedAggregateOf(k, map[string]string{"job": "", "instance": ""}, c.pin(job))`)}},
	{[]string{"1m:flag-name"}, "the retention flag of any name", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `map[string]string{"name": "retentionPeriod", "job": job}`, `map[string]string{"job": job}`)}},
	{[]string{"1m:flag-job"}, "the retention flag of any job", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `map[string]string{"name": "retentionPeriod", "job": job}`, `map[string]string{"name": "retentionPeriod"}`)}},
	{[]string{"369#1", "1m:carries-value"}, "a label's presence checked, not its value", restoration{pkg: pSource, run: "^TestScalarNamesItsSeries$",
		edits: one("internal/source/decoders.go", `if !ok || (w != "" && got != w) {`, `if _, _ = got, w; !ok {`)}},
	{[]string{"1m:aggregate-exact"}, "an aggregate's extra labels accepted", restoration{pkg: pSource, run: "^TestScalarNamesItsSeries$",
		edits: one("internal/source/decoders.go", `if len(v.samples[0].labels) != len(by) || !v.carries(0, by) {`, `if !v.carries(0, by) {`)}},
	// ---- phase 1m item 4 (session 466): a Kubernetes list is one whole list
	{[]string{"345#6", "1m:list-envelope"}, "a list read without its envelope", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", "if why := listFault(r, d); why != \"\" {", "if why := listFault(r, d); false && why != \"\" {")}},
	{[]string{"345#6", "1m:list-continue"}, "a list with a continue token read as whole", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", `if c, ok := d.optStr("metadata.continue"); !ok || c != "" {`, `if c, ok := d.optStr("metadata.continue"); false && (!ok || c != "") {`)}},
	{[]string{"345#6", "1m:list-remaining"}, "a list with a remaining count read as whole", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", `if d.has("metadata.remainingItemCount") {`, `if false {`)}},
	{[]string{"e4#28", "345#6", "1m:kind-group"}, "a kind checked without its API group", restoration{pkg: pSource, run: "^TestKubeIdentity$",
		edits: one("internal/source/ident.go", "case o.kind != r.Kind || o.group != r.Group:", "case o.kind != r.Kind:")}},
	// ---- phase 1m item 6 (session 466): exact numbers
	{[]string{"345#10", "1m:count-float"}, "a count read through a float", restoration{pkg: pSource, run: "^TestCountsReadExactly$",
		edits: one("internal/source/doc.go", "\tif k == value.Count || k == value.Bytes {\n\t\treturn d.whole0(path, k)\n\t}\n", "")}},
	{[]string{"345#10", "1m:max-exact"}, "2^53, a rounded 2^53+1, measured", restoration{pkg: pSource, run: "^TestCountsReadExactly$",
		edits: one("internal/value/value.go", "v != math.Trunc(v) || v >= MaxExact) {", "v != math.Trunc(v) || v > MaxExact) {")}},
	{[]string{"369#7", "1m:time-float"}, "the evaluation time compared as a float", restoration{pkg: pSource, run: "^TestEvaluationTimeExact$",
		edits: one("internal/source/decoders.go", "f.At != 0 && r.Cmp(big.NewRat(f.At, 1)) != 0 {", "f.At != 0 && func() bool { x, _ := r.Float64(); return x != float64(f.At) }() {")}},
	{[]string{"1m:limit-in-doubt"}, "a disputed stream limit read as none", restoration{pkg: pCollect, run: "^TestStreamLimitInDoubtIsNotNone$",
		edits: one("internal/collect/recipes.go", "\tif st.MaxBytes.State == value.NotApplicable {\n", "\tif !st.MaxBytes.Known() {\n")}},
	// ---- phase 1m item 3 (session 466): an index not whole answers no key
	{[]string{"345#5", "1m:index-whole"}, "a key found once in an index that is not whole", restoration{pkg: pSource, run: "^TestIndex$",
		edits: one("internal/source/ident.go", "\tcase !x.whole:\n\t\treturn nil, value.Incomplete\n\tcase len(ds) == 1:\n\t\treturn ds[0], value.Found\n", "\tcase len(ds) == 1:\n\t\treturn ds[0], value.Found\n\tcase !x.whole:\n\t\treturn nil, value.Incomplete\n")}},
	{[]string{"345#5", "1m:roster-absent"}, "a replicated stream with no follower listed read as complete", restoration{pkg: pCollect, run: "^TestReplicaRosterIsTheClusters$",
		edits: one("internal/collect/inventory.go", "\t\t\tst.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Missing), value.Unread(value.Count, value.Missing)\n\t\t}\n", "\t\t}\n")}},
	{[]string{"345#5", "1m:roster-members"}, "followers not reconciled to the servers read", restoration{pkg: pCollect, run: "^TestReplicaRosterIsTheClusters$",
		// with the copies check of 466#5 off too: it catches the same roster
		// by another path, so restoring one alone restores nothing
		edits: []srcEdit{{"internal/collect/inventory.go", "l != value.Absent || inRoster != len(byName.Keys()) {", "l != value.Absent || (inRoster != len(byName.Keys()) && false) {"}, {"internal/collect/inventory.go", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] {", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] && false {"}}}},
	{[]string{"345#5", "1m:roster-leader"}, "the leader listed as its own follower", restoration{pkg: pCollect, run: "^TestReplicaRosterIsTheClusters$",
		edits: []srcEdit{{"internal/collect/inventory.go", "if _, l := byName.Get(lead.Server); l != value.Absent || inRoster", "if _, l := byName.Get(lead.Server); (l != value.Absent && false) || inRoster"}, {"internal/collect/inventory.go", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] {", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] && false {"}}}},
	// ---- phase 1m item 1, class ownership-compared-after-identity-loss (session 466)
	{[]string{"369#8", "1m:owner-uid-agree"}, "owners agreed by rendered name alone", restoration{pkg: pCollect, run: "^TestClaimOwnerIsOneIncarnation$",
		edits: one("internal/collect/inventory.go", "\tif v.Known() && len(uids) != 1 {\n", "\tif false {\n")}},
	{[]string{"369#8", "1m:owner-uid-dropped"}, "a controller's uid dropped before agreement", restoration{pkg: pCollect, run: "^TestClaimOwnerIsOneIncarnation$",
		edits: one("internal/collect/inventory.go", `return c.names.N(value.NOwner, ref.Kind+"/"+ref.Name, ""), ref.UID`, `return c.names.N(value.NOwner, ref.Kind+"/"+ref.Name, ""), ""`)}},
	// ---- phase 1m item 1, class generator-blesses-unchanged-wrong-answers (session 466):
	// wrong healthy answers the generator alone does not see
	{[]string{"369#3", "1m:growth-added"}, "a volume's growth computed by addition", restoration{pkg: pCollect, run: "^TestHealthyValuesByHand$",
		edits: one("internal/collect/inventory.go", "value.Minus(value.Bytes, v.Used, past(d7, 7))", "value.Sum(value.Bytes, v.Used, past(d7, 7))")}},
	{[]string{"369#3", "1m:db-growth-added"}, "the database's growth computed by addition", restoration{pkg: pCollect, run: "^TestHealthyValuesByHand$",
		edits: one("internal/collect/inventory.go", "db.Growth7d = value.Minus(value.Bytes, db.Bytes, old.ScalarOf(value.Bytes, asked))", "db.Growth7d = value.Sum(value.Bytes, db.Bytes, old.ScalarOf(value.Bytes, asked))")}},
	{[]string{"369#3", "1m:days-divisor"}, "days to full over a 30-day rate from a 7-day growth", restoration{pkg: pCollect, run: "^TestHealthyValuesByHand$",
		edits: one("internal/collect/inventory.go", "value.Scale(value.BytesDay, v.Growth7d, 1.0/7)", "value.Scale(value.BytesDay, v.Growth7d, 1.0/30)")}},
	{[]string{"369#3", "1m:per-message"}, "a stream's bytes a day from messages over bytes", restoration{pkg: pCollect, run: "^TestHealthyValuesByHand$",
		edits: one("internal/collect/recipes.go", "value.Div(value.Bytes, st.Bytes, st.Messages)", "value.Div(value.Bytes, st.Messages, st.Bytes)")}},
	// ---- phase 1m item 6 (session 466): the SQL bracket and read budgets
	{[]string{"345#2", "1m:guard-false"}, "a guard that answers false read as held", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: one("internal/source/sql.go", "\t\tif !ok || !held {\n", "\t\tif _ = held; !ok && false {\n")}},
	{[]string{"345#2", "1m:guard-oid"}, "the catalog's oid checked only after the scan", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: one("internal/source/sql.go", `"c.oid = " + lit + "::regclass and c.oid = " + Literal(oid) + "::oid and c.relkind`, `"c.oid = " + lit + "::regclass and c.relkind`)}},
	{[]string{"345#13", "1m:stderr-cap"}, "stderr kept whole", restoration{pkg: pSource, run: "^TestKubectlStderrIsCapped$",
		edits: one("internal/source/source.go", "stderr := &head{max: 64 << 10}", "stderr := &head{max: 1 << 30}")}},
	// ---- phase 1m item 6 (session 466): verdicts keep the weakest input's provenance
	{[]string{"345#12", "e2#24", "1m:min-prov"}, "the smallest value keeps only its own provenance", restoration{pkg: pValue, run: "^TestVerdictsKeepTheWeakestInput$",
		edits: one("internal/value/value.go", "\treturn keep(*best, weakest)\n", "\treturn *best\n")}},
	{[]string{"345#12", "e2#24", "1m:latest-prov"}, "the latest time keeps only its own provenance", restoration{pkg: pValue, run: "^TestVerdictsKeepTheWeakestInput$",
		edits: one("internal/value/value.go", "\treturn keep(best, weakest)\n", "\treturn best\n")}},
	{[]string{"345#12", "e2#24", "1m:decide-prov"}, "a proven outcome keeps only its rule's provenance", restoration{pkg: pValue, run: "^TestVerdictsKeepTheWeakestInput$",
		edits: one("internal/value/logic.go", "\t\tword = proven[0].Word\n\t}\n", "\t\treturn keep(W(set, proven[0].Word), proven[0].When)\n\t}\n")}},
	// ---- phase 1m item 5 (session 466): recovery evidence
	{[]string{"345#8", "e4#19", "1m:backup-incarnation"}, "a Backup of an earlier Cluster of the same name counted", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/recipes.go", "\t\t\tcase at.Before(born):\n", "\t\t\tcase at.Before(born) && false:\n")}},
	{[]string{"345#8", "1m:backup-unknown-creation"}, "a Backup of no known creation taken as an earlier Cluster's", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/recipes.go", "\t\t\tcase !bornOK || !ok || at.Equal(born):\n", "\t\t\tcase !bornOK || (!ok && false) || at.Equal(born):\n")}},
	{[]string{"345#8", "e4#19", "1m:location-identity"}, "two snapshot objects at one location counted as two", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/recipes.go", "if _, lk := byLoc.Get(l); lk == value.Ambiguous {", "if _, lk := byLoc.Get(l); lk == value.Ambiguous && false {")}},
	{[]string{"345#8", "1m:chunk-window"}, "the chunk-span rate over backfilled history", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/inventory.go", "  and ch.range_end > now() - interval '30 days' and ch.range_end <= now() + interval '1 day'\n", "")}},
	{[]string{"345#8", "1m:zero-time"}, "a zero-time sentinel read as a time", restoration{pkg: pSource, run: "^TestTimeValues$",
		edits: one("internal/source/doc.go", "\tif t.IsZero() || !t.After(time.Unix(0, 0)) {\n", "\tif false {\n")}},
	// ---- phase 1m item 7 (session 466): the owners' parsers, at their edges
	{[]string{"345#11", "e2#83", "1m:cron-tz"}, "a schedule with TZ, which Kubernetes refuses, read as one", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", `if len(s) > 100 || strings.Contains(s, "TZ") {`, `if len(s) > 100 {`)}},
	{[]string{"345#11", "e2#83", "1m:cron-five"}, "a schedule read by the five-field subset", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", "\tif _, err := cron.ParseStandard(s); err != nil {\n", "\tif _, err := cron.ParseStandard(s); err != nil || len(strings.Fields(s)) != 5 {\n")}},
	{[]string{"345#11", "e4#70", "1m:duration-minutes"}, "a retention in minutes, which VictoriaMetrics refuses, accepted", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", "\tif strings.HasSuffix(value, \"m\") {\n", "\tif strings.HasSuffix(value, \"m\") && false {\n")}},
	{[]string{"345#11", "e4#70", "1m:duration-max"}, "a retention over the owner's 100 years read", restoration{pkg: pValue, run: "^TestCanonicalWords$",
		edits: one("internal/value/names.go", "\tif err != nil || msecs/msecsPer31Days > maxMonths {\n", "\tif _ = msecs; err != nil {\n")}},
	{[]string{"345#11", "e2#88", "1m:quantity-clamp"}, "a quantity the owner clamped read as a size", restoration{pkg: pSource, run: "^TestParseQuantity$",
		edits: one("internal/source/doc.go", "q.CmpInt64(math.MaxInt64) >= 0 {", "q.CmpInt64(math.MaxInt64) > 0 {")}},
	{[]string{"345#8", "1m:first-zero-none"}, "NATS's zero first time, its \"none\", read as malformed", restoration{pkg: pCollect, run: "^TestStreamFirstTime$",
		edits: one("internal/collect/inventory.go", `t, n := s.TimeOrNone("state.first_ts"), s.Num("state.messages", value.Count)`, `t, n := s.Time("state.first_ts"), s.Num("state.messages", value.Count)`)}},
	{[]string{"345#8", "1m:first-zero-messages"}, "a zero first time beside messages read as none", restoration{pkg: pCollect, run: "^TestStreamFirstTime$",
		edits: one("internal/collect/inventory.go", "\tcase (t.State == value.NotApplicable) != (n.F() == 0):\n", "\tcase false:\n")}},
	// ---- Codex review 466 (session 466, entry 2)
	{[]string{"466#1", "1m:etcd-failed-keyed"}, "a failed etcd attempt with no location voids the ready count", restoration{pkg: pCollect, run: "^TestRecoveryIdentityAndAttempts$",
		edits: one("internal/collect/recipes.go", "byLoc := source.IndexBy(readyFiles, fs.OK(), source.SnapshotFile)", "byLoc := source.IndexBy(fs.Items(\"items\"), fs.OK(), source.SnapshotFile)")}},
	{[]string{"466#4", "1m:etcd-node-identity"}, "one path on two nodes taken as one file", restoration{pkg: pCollect, run: "^TestRecoveryIdentityAndAttempts$",
		edits: one("internal/collect/recipes.go", "byLoc := source.IndexBy(readyFiles, fs.OK(), source.SnapshotFile)", "byLoc := source.IndexBy(readyFiles, fs.OK(), source.ByField(\"spec.location\"))")}},
	{[]string{"466#4", "1m:backup-counts-incarnation"}, "an earlier Cluster's Backups counted in the Cluster's figures", restoration{pkg: pCollect, run: "^TestRecoveryIdentityAndAttempts$",
		edits: one("internal/collect/recipes.go", "\t\t\t\tcontinue // an earlier Cluster's\n", "\t\t\t\t// an earlier Cluster's\n")}},
	{[]string{"466#4", "1m:backup-same-second"}, "a Backup of the Cluster's own second taken as this Cluster's", restoration{pkg: pCollect, run: "^TestRecoveryIdentityAndAttempts$",
		edits: one("internal/collect/recipes.go", "\t\t\tcase !bornOK || !ok || at.Equal(born):\n", "\t\t\tcase !bornOK || !ok:\n")}},
	{[]string{"466#6", "1m:wire-whole"}, "a whole number read from the float its text rounded to", restoration{pkg: pSource, run: "^TestWholeNumbersFromTheWireText$",
		edits: one("internal/source/decoders.go", "if (k == value.Count || k == value.Bytes) && !v.samples[0].exact {", "if (k == value.Count || k == value.Bytes) && !v.samples[0].exact && false {")}},
	{[]string{"466#6", "466#7", "1m:quantity-exponent"}, "a quantity's exponent left to the owner's narrowing parser", restoration{pkg: pSource, run: "^TestWholeNumbersFromTheWireText$",
		edits: one("internal/source/doc.go", "err != nil || e > 64 || e < -64 {", "err != nil || e > 1<<62 {")}},
	{[]string{"466#2", "1m:rate-is-leader"}, "a series no longer the leader's read as the rate", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `"server_id": sid, "is_stream_leader": "true"})`, `"server_id": sid})`)}},
	{[]string{"466#2", "1m:rate-server-id"}, "a reused server name's series read as the leader's", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `"server_id": sid, "is_stream_leader": "true"})`, `"is_stream_leader": "true"})`)}},
	{[]string{"466#2", "1m:store-pin"}, "a store's reads from different instances", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `return v.PinnedAggregateOf(k, map[string]string{"job": job, "instance": ""}, c.pin(job))`, `return v.AggregateOf(k, map[string]string{"job": job, "instance": ""})`)}},
	{[]string{"466#5", "1m:roster-copies"}, "a roster that disagrees with the servers' copies read as current", restoration{pkg: pCollect, run: "^TestRosterAgreesWithTheCopies$",
		edits: one("internal/collect/inventory.go", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] {", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] && false {")}},
	{[]string{"466#3", "1m:render-caps"}, "rules rendered without the destination's rule APIs", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\t}, caps)", "\t}, chartutil.DefaultCapabilities)")}},
	{[]string{"466#3", "1m:render-list"}, "a rendered List's rules skipped", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\t\tif m.Items != nil || strings.HasSuffix(m.Kind, \"List\") {\n\t\t\tdocs = m.Items\n\t\t}\n", "")}},
	{[]string{"466-sweep-R2", "1m:bare-path-local"}, "an absolute path keyed as a remote file", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/source/ident.go", `if strings.HasPrefix(loc, "file://") || strings.HasPrefix(loc, "/") {`, `if strings.HasPrefix(loc, "file://") {`)}},
	{[]string{"466-sweep-R13", "1m:schedule-unread"}, "a schedule not read taken as running", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/collect/recipes.go", "if any := value.Or(suspended...); !any.Known() || any.True() {", "if any := value.Or(suspended...); any.True() {")}},
	{[]string{"466-sweep-R1", "1m:age-fresh-clock"}, "a claim's age from a clock read after the evaluation time", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/collect/inventory.go", "return time.Unix(c.src.At, 0).Sub(t).Hours() / 24, true", "_ = time.Unix\n\treturn c.Now().Sub(t).Hours() / 24, true")}},
	{[]string{"466e10#8", "1m:render-items"}, "an object with items but no List kind not expanded", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if m.Items != nil || strings.HasSuffix(m.Kind, \"List\") {", "if strings.HasSuffix(m.Kind, \"List\") {")}},
	{[]string{"466e10#2", "1m:path-alias"}, "file:///a and /a keyed as two files", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/source/ident.go", `"\x00" + strings.TrimPrefix(loc, "file://"), ok && n != ""`, `"\x00" + loc, ok && n != ""`)}},
	{[]string{"466e10#5", "1m:flag-pin"}, "a store's flag from another instance than its size", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `v.PinnedOneLabelOf("value", "duration-flag", map[string]string{"name": "retentionPeriod", "job": job}, c.pin(job))`, `v.OneLabelOf("value", "duration-flag", map[string]string{"name": "retentionPeriod", "job": job})`)}},
	{[]string{"466e10#6", "1m:one-replica-copies"}, "a one-replica stream held by two servers read as one replica", restoration{pkg: pCollect, run: "^TestOneReplicaHeldByOneServer$",
		edits: one("internal/collect/inventory.go", "\t\t\tif len(copies) != 1 {\n", "\t\t\tif false {\n")}},
	{[]string{"466e10#7", "1m:keyed-exact"}, "a keyed count read from the float its text rounded to", restoration{pkg: pSource, run: "^TestWholeNumbersFromTheWireText$",
		edits: one("internal/source/read.go", "\t\tif (k == value.Count || k == value.Bytes) && !x.exact {\n", "\t\tif false {\n")}},
	// ---- Codex review 369 entry 10 (session 369)
	{[]string{"369e10#3"}, "phase Unknown skipped", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/inventory.go", "unsure := !phase.Known() || value.Is(phase, \"Unknown\").True()", "unsure := !phase.Known()")}},
	{[]string{"369e10#3"}, "a status outside the spec dropped", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/inventory.go", "\t\t\t\tif !inSpec[ct] {\n", "\t\t\t\tif false && !inSpec[ct] {\n")}},
	{[]string{"369e10#4"}, "ranking rows not identified", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/recipes.go", "\t\tcase !identified:\n", "\t\tcase false && !identified:\n")}},
	{[]string{"369e10#5"}, "refresh keys foreign to compression", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/inventory.go", "for _, p := range []string{\"retention\", \"compression\"} {", "for _, p := range []string{\"retention\", \"compression\", \"refresh\"} {")}},
}

func TestRestoredDefects(t *testing.T) {
	if os.Getenv("DATA_REGISTER_RESTORE") == "" || testing.Short() {
		t.Skip("set DATA_REGISTER_RESTORE=1 to restore every cited defect (a few minutes)")
	}
	type result struct {
		c             cited
		failed, other bool
		otherBy, by   string
	}
	var mu sync.Mutex
	var results []result
	sem := make(chan struct{}, 4)
	t.Run("each", func(t *testing.T) {
		for _, c := range restoredDefects {
			c := c
			t.Run(strings.Join(c.ids, ",")+" "+c.what, func(t *testing.T) {
				t.Parallel()
				sem <- struct{}{}
				defer func() { <-sem }()
				c.restoration.id = strings.Join(c.ids, ",") + " " + c.what
				failed, out := restoreAndRun(t, c.restoration)
				r := result{c: c, failed: failed, by: failures(out)}
				// the credit is the cited test's: another test failing is
				// not it (Codex review 369 #10)
				if failed && !citedFailed(c.run, r.by) {
					r.failed = false
				}
				if !failed {
					// does any test of the module catch it?
					all := c.restoration
					all.pkg, all.run = "...", "."
					other, out := restoreAndRun(t, all)
					r.other, r.otherBy = other, failures(out)
				}
				mu.Lock()
				results = append(results, r)
				mu.Unlock()
			})
		}
	})
	sort.Slice(results, func(i, j int) bool { return results[i].c.ids[0] < results[j].c.ids[0] })
	var b strings.Builder
	for _, r := range results {
		verdict := "fails: " + r.by
		if !r.failed {
			// a restoration its test does not catch is a credit that does
			// not hold: the matrix fails, it does not only log
			t.Errorf("%s %s: the cited test %s does not fail with the defect restored", strings.Join(r.c.ids, ","), r.c.what, r.c.run)
			verdict = "PASSES"
			if r.other {
				verdict += "; caught elsewhere by " + strings.TrimSpace(r.otherBy)
			} else {
				verdict += "; nothing in the module fails"
			}
		}
		fmt.Fprintf(&b, "%s | %s | %s %s | %s\n", strings.Join(r.c.ids, ","), r.c.what, r.c.pkg, r.c.run, verdict)
	}
	t.Logf("\n%s", b.String())
}

// citedFailed reports whether a test named by run (an anchored
// alternation of test names) is among the failures.
func citedFailed(run, by string) bool {
	failed := map[string]bool{}
	for _, f := range strings.Fields(by) {
		failed[f] = true
	}
	for _, name := range strings.Split(strings.Trim(run, "^$()"), "|") {
		if failed[strings.Trim(name, "^$")] {
			return true
		}
	}
	return false
}

// failures are the top-level tests that failed in go test output.
func failures(out string) string {
	var fs []string
	for _, l := range strings.Split(out, "\n") {
		if strings.HasPrefix(l, "--- FAIL: ") {
			f := strings.Fields(strings.TrimPrefix(l, "--- FAIL: "))
			fs = append(fs, f[0])
		}
	}
	return strings.Join(fs, " ")
}

// broken is the broken collector of that id: by name, not by position,
// so a credit cannot drift onto another collector (review 466 R15 sweep).
func broken(id string) restoration {
	for _, b := range brokenCollectors {
		if b.id == id {
			return b
		}
	}
	panic("no broken collector " + id)
}
