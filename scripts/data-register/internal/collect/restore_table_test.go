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
	pSource   = "internal/source"
	pValue    = "internal/value"
	pCollect  = "internal/collect"
	pInv      = "internal/inventory"
	pReport   = "internal/report"
	pContract = "internal/contract"
	pCmd      = "cmd/data-register"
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
		edits: one("internal/source/ident.go", "\t\tf.logf(\"%s: /jsz does not describe the account\", read)\n\t\treturn nil, f.failed(&Problem{Read: read, Kind: Mismatch})\n", "\t\ta = d.Items(\"account_details\")[0]\n")}},
	// ---- P2 binding and ownership
	{[]string{"e4#15"}, "a controller reference compared by kind and name, not uid", restoration{pkg: pSource, run: "^TestControlledBy$",
		edits: one("internal/source/ident.go", "\tif r.UID != o.uid {\n\t\treturn value.Bool(false)\n\t}", "\tif r.Kind != o.kind || r.Name != o.name {\n\t\treturn value.Bool(false)\n\t}\n\tif r.UID != o.uid {\n\t\treturn value.Bool(true)\n\t}")}},
	{[]string{"e4#15"}, "a controller reference without a uid accepted", restoration{pkg: pSource, run: "^TestControlledBy$",
		edits: one("internal/source/ident.go", `if !ok1 || !ok2 || !ok3 || r.Kind == "" || r.Name == "" || r.UID == "" {`, `if !ok1 || !ok2 || r.Kind == "" || r.Name == "" || ok3 != ok3 {`)}},
	{[]string{"e4#73"}, "a claim's owner taken from the first pod listed", restoration{pkg: pCollect, run: "^TestClaimOwnerNeedsAgreement$",
		edits: one("internal/collect/inventory.go", "c.inv.owners[cl] = agreeOwners(os)", "c.inv.owners[cl] = os[0].name")}},
	// ---- P3 exactly one
	{[]string{"e2#64", "e4#45"}, "a node's filesystem read by overwrite", restoration{pkg: pCollect, run: "^TestTwoRootFilesystemsOfOneNode$",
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
		edits: one("internal/source/doc.go", "\tif bad {\n\t\td.fail(full, \"not an object on the way, or a column the row does not have\")\n\t}\n", "")}},
	{[]string{"e4#48"}, "a Cluster without status answers", restoration{pkg: pCollect, run: "^TestClusterWithoutStatus$",
		edits: one("internal/collect/recipes.go", "\tcl.At(\"status\") // a Cluster the operator has not reconciled is no answer\n", "")}},
	// ---- P8 one moment
	{[]string{"e4#47"}, "another server process than the first read's accepted", restoration{pkg: pSource, run: "^TestQueryBracket$",
		edits: one("internal/source/sql.go", "\tcase f.server != server:\n", "\tcase false:\n")}},
	{[]string{"e4#10", "e4#13"}, "tokens differing before and after the read accepted", restoration{pkg: pSource, run: "^TestQueryBracket$",
		edits: one("internal/source/sql.go", "\tif before != after {\n", "\tif false && before != after {\n")}},
	// ---- P9 bounded
	{[]string{"e2#31", "e2#49"}, "no deadline on a kubectl call", restoration{pkg: pSource, run: "^TestKubectlIsBounded$",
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
	{[]string{"e4#3", "e6#3"}, "an undeclared workload named", restoration{pkg: pValue, run: "^TestNamesN$",
		edits: one("internal/value/names.go", "\tcase NNode, NOwner, NServer, NStorageClass, NVolume, NWorkload:", "\tcase NWorkload:\n\t\treturn true\n\tcase NNode, NOwner, NServer, NStorageClass, NVolume:")}},
	// ---- this session's fixes (phase 1h)
	{[]string{"1h:images"}, "images keyed by their first name", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/source/ident.go", "\t\t\tout = append(out, s)\n\t\t}\n\t\treturn out, true\n", "\t\t\tout = append(out, s)\n\t\t}\n\t\treturn out[:1], true\n")}},
	{[]string{"1h:bound-pv"}, "a claim naming a PV the list lacks read as unbound", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/source/ident.go", "\tcase value.Absent:\n\t\t// the claim names a volume the list does not hold: the claim and\n\t\t// the list disagree, which is not a claim with no volume\n\t\treturn nil, value.Incomplete\n", "")}},
	{[]string{"1h:replicas"}, "replica counts not applicable under a conflict", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: one("internal/collect/inventory.go", "\tcase conflict:\n\t\tst.ReplicasCurrent, st.ReplicasTotal = value.Unread(value.Count, value.Conflict), value.Unread(value.Count, value.Conflict)\n", "\tcase conflict:\n\t\tst.ReplicasCurrent, st.ReplicasTotal = value.NA(value.Count, \"\"), value.NA(value.Count, \"\")\n")}},
	{[]string{"1h:longhorn-node"}, "Longhorn disk metrics for a node Longhorn's list lacks", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\t\t\tcase hasNode(lcap, name) || hasNode(luse, name):\n", "\t\t\t\tcase false:\n"}}}},
	{[]string{"1h:absent-na"}, "catalog rows absent read as no estimate", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		// an absent column is refused for every reader too (1ma:sql-column)
		edits: []srcEdit{{"internal/collect/inventory.go", `est := r.NumOrNull("rows", value.Count, value.NA(value.Count, ""))`, `est := r.OptNum("rows", value.Count, value.NA(value.Count, ""))`},
			{"internal/source/doc.go", "return nil, full, false, !has && d.s.rows", "return nil, full, false, false"}}}},
	// ---- phase 1ma, the presweep of item 8
	{[]string{"1ma:declared-paused"}, "a job declared paused reported as declared nowhere", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: one("internal/report/report.go", "\t\tknown[d.Table+\" \"+d.Policy] = true\n", "\t\tif d.Paused {\n\t\t\tcontinue\n\t\t}\n\t\tknown[d.Table+\" \"+d.Policy] = true\n")}},
	{[]string{"1ma:part-month"}, "a stated retention with no interval skipped without a word", restoration{pkg: pReport, run: "^TestContractDriftSeesEveryRetentionJob$",
		edits: one("internal/report/report.go", "r != \"\" && !contract.IsUnknown(r) {", "false && r != \"\" && !contract.IsUnknown(r) {")}},
	{[]string{"1ma:rule-beside-chart"}, "a rule file beside a chart's templates taken as deployed", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "return ok && slices.ContainsFunc(renderedParts, func(p string) bool { return strings.HasPrefix(in, p) })", "return ok && in != \"\"")}},
	// ---- phase 1ma item 5: every rule Argo CD deploys
	{[]string{"1ma:rules-one-chart"}, "rules read from the observability chart only", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/inventory.go", "\tfor app, files := range apps {\n", "\tfor app, files := range apps {\n\t\tif app.Path != \"k8s/platform/observability\" {\n\t\t\tcontinue\n\t\t}\n")}},
	{[]string{"1ma:dep-not-vendored"}, "a dependency that is not vendored left out", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "\t\tif err != nil && !errors.Is(err, fs.ErrNotExist) {\n", "\t\tif errors.Is(err, fs.ErrNotExist) {\n\t\t\tcontinue\n\t\t}\n\t\tif err != nil && !errors.Is(err, fs.ErrNotExist) {\n")}},
	{[]string{"1ma:dep-version"}, "a dependency held at another version than the pin", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "\t\t\tif v != d.Version {", "\t\t\tif false && v != d.Version {")}},
	{[]string{"1ma:crd-apis"}, "a rule gated on a custom resource's API left out", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "caps.APIVersions = append(caps.APIVersions, gv, gv+\"/\"+crd.Spec.Names.Kind)", "_ = gv")}},
	{[]string{"1ma:kube-version"}, "charts rendered for Helm's default Kubernetes version", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/deployed.go", "\tcaps.KubeVersion = *kv\n", "\t_ = kv\n")}},
	{[]string{"1ma:kustomization"}, "a kustomization read as plain manifests", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "os.Stat(filepath.Join(root, a.Path, k)); err == nil {", "os.Stat(filepath.Join(root, a.Path, k)); false && err == nil {")}},
	{[]string{"1ma:hook-rule"}, "a hook's rules read as deployed", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if _, ok := o.Metadata.Annotations[k]; ok {", "if _, ok := o.Metadata.Annotations[k]; false && ok {")}},
	{[]string{"1ma:app-source"}, "an application's unknown source fields ignored", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "\tdec.KnownFields(true)\n", "")}},
	{[]string{"1ma:app-generator"}, "a generator that is not a list left out", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "\t\tif !ok || len(g) != 1 {\n", "\t\tif !ok {\n\t\t\tcontinue\n\t\t}\n\t\tif len(g) != 1 {\n")}},
	// ---- phase 1ma item 4: what the compiler refuses, opened again
	{[]string{"1ma:open-runner"}, "the cluster's reader callable from outside source", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/source.go", "func (k kubectl) run(args", "func (r Runner) Kubectl(args ...string) ([]byte, error) { return r.run(args...) }\n\nfunc (k kubectl) run(args")}},
	{[]string{"1ma:open-key"}, "an index key that hands its text to any caller", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Of reads it.\nfunc (k Key) Of(d *Doc) (string, bool) { return k.of(d) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"1ma:open-callback"}, "a callback given response text", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Each reads them.\nfunc (k Key) Each(d *Doc, f func(string)) { s, _ := k.of(d); f(s) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"1ma:open-named"}, "response text under a named string type", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Text is text.\ntype Text string\n\n// Text reads it.\nfunc (k Key) Text(d *Doc) Text { s, _ := k.of(d); return Text(s) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591r2#9", "1ma:open-flag"}, "a reading's flag beside a value, not said to be presence", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Good reads it.\nfunc (k Key) Good(d *Doc) (*Doc, bool) { s, _ := k.of(d); return d, s == \"good\" }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591r2#9", "1ma:open-in-chan"}, "a type with response text sent through a channel", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "type sent struct{ d *Doc }\n\n// Text reads it.\nfunc (s sent) Text() string { x, _ := s.d.str(\"x\"); return x }\n\n// Send sends it.\nfunc (k Key) Send(d *Doc) chan sent { return nil }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591r2#9", "1ma:open-in-callback"}, "a type with response text given to a callback", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "type given struct{ d *Doc }\n\n// Text reads it.\nfunc (s given) Text() string { x, _ := s.d.str(\"x\"); return x }\n\n// With gives it.\nfunc (k Key) With(d *Doc, f func(given)) { f(given{d}) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591r2#9", "1ma:open-in-struct"}, "a type with response text in a struct with no name", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "type held struct{ d *Doc }\n\n// Text reads it.\nfunc (s held) Text() string { x, _ := s.d.str(\"x\"); return x }\n\n// Hold holds it.\nfunc (k Key) Hold(d *Doc) (x struct{ H held }) { x.H = held{d}; return x }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591r2#9", "1ma:window-or"}, "a time window beside an or taken as a bound", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "`\\b(or|not|true|false|unknown)\\b`", "`\\bneither\\b`")}},
	{[]string{"591r2#9", "1ma:quoted-case"}, "two quoted columns that differ in case taken as one", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "i < len(parts); i += 2", "i < len(parts); i++")}},
	{[]string{"591#9", "1ma:open-slice"}, "a slice passed in and filled with response text", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Into fills out.\nfunc (k Key) Into(d *Doc, out []string) { out[0], _ = k.of(d) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591#9", "1ma:open-named-callback"}, "a callback under a name given response text", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Taker takes text.\ntype Taker func(string)\n\n// Give gives it.\nfunc (k Key) Give(d *Doc, f Taker) { s, _ := k.of(d); f(s) }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591#9", "1ma:open-anonymous"}, "response text in a struct with no name", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Both reads it.\nfunc (k Key) Both(d *Doc) (x struct{ Text string }) { x.Text, _ = k.of(d); return x }\n\n// Keys is Key for an item with several (Group).\n")}},
	{[]string{"591#9", "1ma:future-bound"}, "an upper bound a day past now", restoration{pkg: pCollect, run: "^TestStaticCheck$",
		edits: one("internal/collect/inventory.go", "and ch.range_end <= now()\n", "and ch.range_end <= now() + interval '1 day'\n")}},
	// ---- the class sweeps after review round 2
	{[]string{"591s2", "1ma:hours-old"}, "a table hours old given a day's rate", restoration{pkg: pCollect, run: "^TestLessThanADay$",
		edits: one("internal/collect/recipes.go", "if window < 1 {", "if window <= 0 {")}},
	{[]string{"591s2", "1ma:traces-hours"}, "a traces store up for hours given a day's rate", restoration{pkg: pCollect, run: "^TestLessThanADay$",
		edits: one("internal/collect/recipes.go", "ok && c.reaches(start, 1).True() {", "ok && upDays > 0 {")}},
	{[]string{"591s2", "1ma:series-young-store"}, "a day's series count from a store made in that day", restoration{pkg: pCollect, run: "^TestLessThanADay$",
		edits: one("internal/collect/recipes.go", "if kept := c.keptSince(vmStoreOf, day); !kept.True() {", "if kept := c.keptSince(vmStoreOf, day); false {")}},
	{[]string{"591s2", "1ma:logs-young-store"}, "a day's log lines from a store hours old", restoration{pkg: pCollect, run: "^TestLessThanADay$",
		edits: one("internal/collect/recipes.go", "if !c.keptSince(vlStoreOf, time.Unix(c.src.At, 0).AddDate(0, 0, -1)).True() {", "if false {")}},
	{[]string{"591s2", "1ma:volume-unheld"}, "a store's limit from a claim no pod is on", restoration{pkg: pCollect, run: "^TestVolumeNoPodHolds$",
		edits: one("internal/collect/recipes.go", "\tif _, ok := c.storePod(key); !ok {", "\tif false {")}},
	{[]string{"591s2", "1ma:db-volume-unheld"}, "the database's volume by name alone", restoration{pkg: pCollect, run: "^TestVolumeNoPodHolds$",
		edits: one("internal/collect/inventory.go", "if _, ok := c.storePod(claim); !ok && l == value.Found {", "if false {")}},
	{[]string{"591s2", "1ma:no-images"}, "a node that reports no images stops the node list", restoration{pkg: pCollect, run: "^TestNodeWithNoImages$",
		edits: one("internal/collect/inventory.go", "n.OptItems(\"status.images\")", "n.Items(\"status.images\")")}},
	{[]string{"591s2", "1ma:no-images-zero"}, "a node that reports no images said to hold none", restoration{pkg: pCollect, run: "^TestNodeWithNoImages$",
		edits: one("internal/collect/inventory.go", "whole && len(imgs) > 0 && len(imgs)", "whole && len(imgs)")}},
	{[]string{"591s2", "1ma:replacing"}, "a bucket whose values replace each other projected to fill", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "case c.inv.sheds[name].True():", "case false:")}},
	{[]string{"591s2", "1ma:bounds-unread"}, "a message limit not known taken as none", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "case !c.inv.sheds[name].Known():", "case false:")}},
	{[]string{"591s2", "1ma:api-kinds"}, "an API kind Argo CD passes left out", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "caps.APIVersions = append(caps.APIVersions, k.GroupVersion().String()+\"/\"+k.Kind)", "_ = k")}},
	{[]string{"591s2", "1ma:project"}, "a rule in a project that may refuse it read as deployed", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/inventory.go", "if len(names) > 0 && app.Project != \"\" && app.Project != \"default\" {", "if false {")}},
	{[]string{"591s2", "1ma:ignored-rule"}, "a live rule Argo CD leaves alone read from its file", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if i.Kind == \"\" || strings.Contains(i.Kind, \"*\") || slices.Contains(ruleKinds, i.Kind) {", "if false {")}},
	{[]string{"591s2", "1ma:ignored-app"}, "a live application's path left alone passed over", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if !strings.HasPrefix(p, \"/spec/syncPolicy/\") {", "if false {")}},
	{[]string{"591s2", "1ma:set-strict"}, "a set's field this does not know passed over", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if err := strictly(&n, &s); err != nil {", "if err := n.Decode(&s); err != nil {")}},
	{[]string{"591s2", "1ma:two-rules"}, "two rules of one name both read", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if o.Metadata.Name != \"\" && seen[id] {", "if false {")}},
	{[]string{"591s2", "1ma:claims-none"}, "no contradiction said of claims not checked", restoration{pkg: pReport, run: "^TestUncollectedSaysSo$",
		edits: one("internal/report/report.go", "case len(differ) == 0 && len(unread) == 0:", "case len(differ) == 0:")}},
	{[]string{"591s2", "1ma:uncollected"}, "a dataset nobody read said to have failed", restoration{pkg: pReport, run: "^TestUncollectedSaysSo$",
		edits: one("internal/report/report.go", "\t\t\tv.Why = value.NotCollected\n", "\t\t\t_ = v\n")}},
	{[]string{"591s2", "1ma:uncollected-claim"}, "a claim on it said to be a malformed field", restoration{pkg: pReport, run: "^TestUncollectedSaysSo$",
		edits: one("internal/report/claims.go", "if d.Rows.Why == value.NotCollected {", "if false {")}},
	{[]string{"591s2", "1ma:young-volume"}, "a young volume's growth counted as checked", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", ", v.DaysToFull.State == value.NotApplicable && v.DaysToFull.Why != value.NoGrowth:", ":")}},
	{[]string{"591s2", "1ma:lint-greatest"}, "a null made zero by greatest", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "|greatest|least)", ")")}},
	{[]string{"591s2", "1ma:lint-isfalse"}, "a window under is false taken as a bound", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "|true|false|unknown)\\b", ")\\b")}},
	{[]string{"591s2", "1ma:lint-cutprefix"}, "a response text decided by its prefix", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "\t\"CutPrefix\": true, \"CutSuffix\": true}", "\t\"X\": true}")}},
	{[]string{"591s2", "1ma:lint-contains"}, "a response text searched by rune", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "!strings.HasPrefix(name, \"Contains\")", "name != \"x\"")}},
	{[]string{"591s2", "1ma:lint-order"}, "two texts ordered", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "token.LSS: true, ", "")}},
	{[]string{"591s2", "1ma:lint-len"}, "a response text decided by its length", restoration{pkg: pCollect, run: "^TestStaticCheckFlagsBadCode$",
		edits: one("internal/collect/lint_test.go", "if compares[x.Op] && (l.lenOfText", "if false && (l.lenOfText")}},
	{[]string{"591s2", "1ma:open-writer"}, "response text written to a writer passed in", restoration{pkg: pSource, run: "^TestSourceExportsNoRawRead$",
		edits: one("internal/source/ident.go", "// Keys is Key for an item with several (Group).\n", "// Dump writes it.\nfunc (k Key) Dump(d *Doc, x interface{ Write([]byte) (int, error) }) { s, _ := k.of(d); x.Write([]byte(s)) }\n\n// Keys is Key for an item with several (Group).\n")}},
	// ---- Codex review 591 round 1: what its class sweeps found
	{[]string{"591s", "591r2#2", "1ma:cagg-jobs"}, "an aggregate's jobs left under its materialization", restoration{pkg: pCollect, run: "^TestAggregateShowsItsJobs$",
		edits: one("internal/collect/inventory.go", "\tj.Hypertable = rel.Name(c.names, value.NRelation, \"name\", \"\")\n", "")}},
	{[]string{"591r2#2", "1ma:policy-target"}, "a policy that acts on another table taken as its label's", restoration{pkg: pCollect, run: "^TestPolicyActsOnAnotherTable$",
		edits: one("internal/collect/inventory.go", "if l != value.Found || !source.SameField(r, rel, \"target\").True() {", "if l != value.Found {")}},
	{[]string{"591r2#2", "1ma:policy-nowhere"}, "a policy on no relation read passed over", restoration{pkg: pCollect, run: "^TestPolicyActsOnAnotherTable$",
		edits: one("internal/collect/inventory.go", "if l != value.Found || !source.SameField(r, rel, \"target\").True() {", "if l != value.Found {\n\t\treturn nil\n\t}\n\tif !source.SameField(r, rel, \"target\").True() {")}},
	{[]string{"591r2#3", "1ma:served-after"}, "a store's answer used though its endpoint changed under the read", restoration{pkg: pCollect, run: "^TestEndpointChangesUnderTheRead$",
		edits: one("internal/collect/recipes.go", "if p != nil || !c.served(d, s) {", "if p != nil {")}},
	{[]string{"591r2#3", "1ma:eval-at"}, "metrics evaluated in the seconds VictoriaMetrics shifts", restoration{pkg: pSource, run: "^TestEvaluatedOutsideTheLatencyWindow$",
		edits: one("internal/source/source.go", "now.Truncate(time.Second).Add(-settled)", "now.Truncate(time.Second)")}},
	{[]string{"591r2#3", "1ma:nocache"}, "a query VictoriaMetrics may evaluate at another time", restoration{pkg: pSource, run: "^TestEvaluatedOutsideTheLatencyWindow$",
		edits: one("internal/source/source.go", "query?nocache=1&query=", "query?query=")}},
	{[]string{"591r2#4", "1ma:directory-empty"}, "an empty directory setting read as none", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "Directory: src.Directory != nil,", "Directory: src.Directory != nil && src.Directory.Include != \"\",")}},
	{[]string{"591r2#4", "1ma:skip-marker"}, "a file Argo CD leaves out read as deployed", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "if strings.Contains(string(b), \"+argocd:skip-file-rendering\") {", "if false {")}},
	{[]string{"591r2#4", "1ma:not-served"}, "a version the API server does not serve taken as an API it has", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "if !v.Served {", "if false {")}},
	{[]string{"591r2#5", "1ma:stream-unnamed"}, "a stream with no name passed over when the totals agree", restoration{pkg: pSource, run: "^TestStreamWithNoName$",
		edits: one("internal/source/bind.go", "whole = whole && streams.Whole()\n", "")}},
	{[]string{"591r2#5", "1ma:store-day"}, "a store's part of a day given as a day", restoration{pkg: pCollect, run: "^TestStoreRateIsAWholeDays$",
		edits: one("internal/collect/recipes.go", "value.And(value.AtLeast(then, 0), c.reaches(made, 1))", "value.And(value.AtLeast(then, 0), value.Not(value.Not(value.Bool(made.Why != \"x\"))))")}},
	{[]string{"591r2#5", "1ma:store-day-series"}, "a store's series that began in the day given as a day's", restoration{pkg: pCollect, run: "^TestStoreRateIsAWholeDays$",
		edits: one("internal/collect/recipes.go", "value.And(value.AtLeast(then, 0), c.reaches(made, 1))", "value.Or(value.AtLeast(then, 0), c.reaches(made, 1))")}},
	{[]string{"591r2#6", "1ma:cagg-drift"}, "an aggregate's stated retention not compared", restoration{pkg: pReport, run: "^TestAggregateRetentionDrift$",
		edits: one("internal/report/report.go", " && ms.Kind != \"cagg\" {", " {")}},
	{[]string{"591r2#7", "1ma:expiring"}, "a stream projected to fill while its backlog expires", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "age+d.Limit.DaysTo.F() > st.MaxAge.F()/86400", "age < 0")}},
	{[]string{"591r2#8", "1ma:cap-uncollected"}, "a dataset not collected counted as checked", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", "\t\tif !collected(c) {\n", "\t\tif false {\n")}},
	{[]string{"591r2#8", "1ma:cap-queue"}, "a queue's growth counted as checked", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", "case l.DaysTo.State == value.NotApplicable && l.DaysTo.Why != value.NoGrowth && l.Used.State != value.NotApplicable:", "case false:")}},
	{[]string{"591r2#8", "1ma:cap-provisional"}, "a follower's figure at the cap stated as measured", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", "\tif v.State == value.Measured {\n", "\tif true {\n")}},
	{[]string{"591r2#8", "1ma:cap-zero-provisional"}, "a measured zero days from a follower's figure", restoration{pkg: pCollect, run: "^TestLimitIsAsSureAsItsFigure$",
		edits: one("internal/collect/recipes.go", "value.As(value.Of(value.Days, 0), l.AtCap.State, l.AtCap.Why)", "value.Of(value.Days, 0)")}},
	{[]string{"591s", "1ma:job-oid"}, "a job of a relation made again taken by its name", restoration{pkg: pCollect, run: "^TestHypertableMadeAgainBetweenReads$",
		edits: one("internal/collect/inventory.go", "l == value.Found && !source.SameField(r, rel, \"oid\").True()", "l == value.Found && !source.SameField(r, rel, \"oid\").Known()")}},
	{[]string{"591s", "1ma:cagg-oid"}, "an aggregate made again taken by its name", restoration{pkg: pCollect, run: "^TestHypertableMadeAgainBetweenReads$",
		edits: one("internal/collect/inventory.go", "!source.SameField(row, rel, \"oid\").True() {\n\t\t\treturn fmt.Errorf(\"sql:caggs", "!source.SameField(row, rel, \"oid\").Known() {\n\t\t\treturn fmt.Errorf(\"sql:caggs")}},
	{[]string{"591s", "1ma:stream-made-again"}, "a day's rate over two streams of one name", restoration{pkg: pCollect, run: "^TestStreamRateIsAWholeDays$",
		edits: one("internal/collect/recipes.go", ", c.reaches(c.inv.made[name], 1))", ")")}},
	{[]string{"591s", "1ma:node-made-again"}, "a new node given its predecessor's filesystem", restoration{pkg: pCollect, run: "^TestNodeYoungerThanTheLookback$",
		edits: one("internal/collect/inventory.go", "if !c.reaches(n.Time(\"metadata.creationTimestamp\"), 0).True() {", "if false {")}},
	{[]string{"591s", "1ma:db-no-volume"}, "a database's size given with no volume read", restoration{pkg: pCollect, run: "^TestDatabaseOfNoVolume$",
		edits: one("internal/collect/inventory.go", "\t\tdb.Bytes = value.Unread(value.Bytes, l.Why()) // of which volume's database is not known\n", "")}},
	{[]string{"591s", "1ma:discard"}, "a full stream's discard policy taken as old", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "\"discard\", st.Discard))\n", "\"discard\", value.W(\"stream.discard\", \"old\")))\n")}},
	{[]string{"591s", "1ma:queue-growth"}, "a queue projected to fill at its publish rate", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "case !value.Is(st.Retention, \"limits\").True():", "case false:")}},
	{[]string{"591s", "1ma:retention-unread"}, "a retention not read projected as a limit's", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "\tcase !value.Is(st.Retention, \"limits\").Known():\n\t\td.Limit.DaysTo = value.Unread(value.Days, st.Retention.Why)\n\tcase !value.Is(st.Retention, \"limits\").True():", "\tcase value.Not(value.Is(st.Retention, \"limits\")).True():")}},
	{[]string{"591s", "1ma:age-unread"}, "an age limit not read taken as none", restoration{pkg: pCollect, run: "^TestStreamProjection$",
		edits: one("internal/collect/recipes.go", "case !st.MaxAge.Known() && st.MaxAge.State != value.NotApplicable:", "case false:")}},
	{[]string{"591s", "1ma:part-claims"}, "one claim's capacity given as two claims'", restoration{pkg: pCollect, run: "^TestSeveralClaimsAreWhole$",
		edits: one("internal/collect/recipes.go", "if len(targets) > 1 && na {", "if false && na {")}},
	{[]string{"591s", "1ma:ephemeral"}, "a pod's own ephemeral claim passed over", restoration{pkg: pSource, run: "^TestClaimsOfAPod$",
		edits: one("internal/source/read.go", "if v.has(\"ephemeral\") {", "if false {")}},
	{[]string{"591s", "1ma:destination"}, "an application of another cluster read as this one's", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if s.Destination.Server != ThisCluster || s.Destination.Name != \"\" {", "if false {")}},
	{[]string{"591s", "1ma:list-strict"}, "a list generator's other fields passed over", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "strictly(&l, &list)", "l.Decode(&list)")}},
	{[]string{"591s", "1ma:beside-appsets"}, "a bootstrap file no application deploys read as deployed", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if !ok && declared[f] != a.Name {", "if false && !ok && declared[f] != a.Name {")}},
	{[]string{"591s", "1ma:chart-as-directory"}, "a chart deployed as plain files rendered", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "if a.Directory {\n\t\treturn nil, fmt.Errorf(\"%s: a chart", "if false {\n\t\treturn nil, fmt.Errorf(\"%s: a chart")}},
	{[]string{"591s", "1ma:label-unknown"}, "a misspelt label read as one not there", restoration{pkg: pContract, run: "^TestOneRetentionAndKnownLabels$",
		edits: one("internal/contract/contract.go", "if p.Property != \"claims\" && !slices.Contains(Labels, p.Property) {", "if false && !slices.Contains(Labels, p.Property) {")}},
	{[]string{"591s", "1ma:second-retention"}, "the first of two stated retentions taken", restoration{pkg: pContract, run: "^TestOneRetentionAndKnownLabels$",
		edits: one("internal/contract/contract.go", "stated > 1 || p[\"element\"] != nil", "p[\"element\"] != nil")}},
	{[]string{"591s", "1ma:cap-unread"}, "a cap list that says none with projections not read", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", "case !l.DaysTo.Known() && l.DaysTo.State != value.NotApplicable:", "case false:")}},
	{[]string{"591s", "1ma:cap-volumes"}, "a cap list that says none with the volumes not read", restoration{pkg: pReport, run: "^TestCapListSaysWhatItDidNotCheck$",
		edits: one("internal/report/report.go", "\tif s.VolumesNotRead {\n\t\tunchecked", "\tif false {\n\t\tunchecked")}},
	{[]string{"591s", "1ma:no-jobs"}, "policies said not live with no job read", restoration{pkg: pReport, run: "^TestNoJobsIsNoDrift$",
		edits: one("internal/report/report.go", "\tif len(s.Jobs) == 0 {\n", "\tif drift = Drift(in.Declared, s.Jobs); len(s.Jobs) == 0 {\n")}},
	{[]string{"591s", "1ma:under-one"}, "a rate under one a day written as none", restoration{pkg: pValue, run: "^TestRoundedFiguresSaySo$",
		edits: one("internal/value/format.go", "n > 0 && n < 0.5", "false && n > 0")}},
	{[]string{"591s", "1ma:about-hours"}, "a length rounded to the hour written as exact", restoration{pkg: pValue, run: "^TestRoundedFiguresSaySo$",
		edits: one("internal/value/format.go", "about %.0f h", "%.0f h")}},
	// ---- Codex review 591 round 1
	{[]string{"591#2", "1ma:exporter"}, "a size and a free space of two exporters paired", restoration{pkg: pCollect, run: "^TestSizeAndFreeOfOneExporter$",
		edits: one("internal/source/bind.go", "if x.labels[\"instance\"] != y.labels[\"instance\"] {", "if false {")}},
	{[]string{"591#2", "1ma:row-oid"}, "a row of a relation made again taken by its name", restoration{pkg: pCollect, run: "^TestHypertableMadeAgainBetweenReads$",
		edits: one("internal/collect/inventory.go", "if !source.SameField(row, rel, \"oid\").True() {", "if !source.SameField(row, rel, \"oid\").Known() {")}},
	{[]string{"591#2", "1ma:young-used"}, "a new claim's use read from its predecessor's sample", restoration{pkg: pCollect, run: "^TestClaimYoungerThanTheLookback$",
		edits: one("internal/collect/inventory.go", "value.When(c.reaches(v.Created, 0), get(now, k, value.NoSample), value.Unread(value.Bytes, value.NoSample))", "get(now, k, value.NoSample)")}},
	{[]string{"591#2", "1ma:young-db"}, "a new claim's database size read from its predecessor's sample", restoration{pkg: pCollect, run: "^TestClaimYoungerThanTheLookback$",
		edits: one("internal/collect/inventory.go", "\t\tdb.Bytes = value.When(c.reaches(v.Created, 0), db.Bytes, value.Unread(value.Bytes, value.NoSample))\n", "")}},
	{[]string{"591#2", "1ma:young-history"}, "growth from a sample the lookback takes from the predecessor", restoration{pkg: pCollect, run: "^TestClaimYoungerThanTheLookback$",
		edits: one("internal/collect/collect.go", "value.Of(value.Days, age), days+back.Hours()/24)", "value.Of(value.Days, age), max(days, back.Hours()/24))")}},
	{[]string{"591#3", "1ma:app-repo"}, "an application of another repository read from this one", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "if src.RepoURL != RepoURL || ", "if src.RepoURL == \"\" || ")}},
	{[]string{"591#3", "1ma:app-revision"}, "an application of another revision read from this one", restoration{pkg: pInv, run: "^TestAppsRefusesWhatItDoesNotRead$",
		edits: one("internal/inventory/deployed.go", "src.TargetRevision != \"HEAD\" && src.TargetRevision != \"main\"", "src.TargetRevision == \"\"")}},
	{[]string{"591#3", "1ma:chart-repo"}, "a dependency of another repository taken for the chart held", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "if strings.TrimSuffix(from[file], \"/\") != strings.TrimSuffix(repo, \"/\") {", "if from[file] == \"\" {")}},
	{[]string{"591#3", "1ma:source-override"}, "Argo CD's source override passed over", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "[]string{\".argocd-source.yaml\", \".argocd-source-\" + a.Name + \".yaml\"}", "[]string{}")}},
	{[]string{"591#4", "1ma:jsonnet"}, "a Jsonnet file passed over", restoration{pkg: pInv, run: "^TestStreamsReadEveryApplication$",
		edits: one("internal/inventory/deployed.go", "case \".jsonnet\":", "case \".jsonnet-\":")}},
	{[]string{"591#5", "1ma:open-retention"}, "a retention of null read as unlimited", restoration{pkg: pCollect, run: "^TestRetentionIsNeverOpen$",
		edits: one("internal/collect/inventory.go", "map[string]bool{\"refresh\": true}", "map[string]bool{\"refresh\": true, \"retention\": true}")}},
	{[]string{"591#5", "1ma:open-declared"}, "a declared retention of null read as unlimited", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "if string(p.Interval) == \"null\" && p.Policy != \"refresh\" {", "if false {")}},
	{[]string{"591#5", "1ma:compressed-null"}, "compressed chunks of an unknown size read as zero bytes", restoration{pkg: pCollect, run: "^TestCompressedWithoutATotal$",
		edits: one("internal/collect/recipes.go", "\"before\", cs.Num(\"before\", value.Bytes)", "\"before\", cs.NumOrNull(\"before\", value.Bytes, value.Of(value.Bytes, 0))")}},
	{[]string{"591#5", "1ma:no-status-never"}, "a Cluster with no status read as never backed up", restoration{pkg: pCollect, run: "^TestClusterWithoutStatusIsNotNever$",
		edits: one("internal/collect/recipes.go", "d.LastSuccess = value.Unread(value.Time, value.Missing); cl.OK() {", "d.LastSuccess = value.Unread(value.Time, value.Missing); true {")}},
	{[]string{"591#6", "1ma:keeps-exact"}, "a float that holds a number and is written as another", restoration{pkg: pValue, run: "^TestKeeps$",
		edits: one("internal/value/interval.go", "\tf, _ := r.Float64()\n", "\tf, exact := r.Float64()\n\tif exact {\n\t\treturn f, true\n\t}\n")}},
	{[]string{"591#6", "1ma:interval-digits"}, "an interval PostgreSQL holds refused", restoration{pkg: pValue, run: "^TestIntervalIsPostgresText$",
		edits: one("internal/value/interval.go", `([+-]?\d{1,10}) days?`, `([+-]?\d{1,7}) days?`)}},
	{[]string{"591#7", "1ma:two-followers"}, "the first of two followers' copies taken as the consumer", restoration{pkg: pCollect, run: "^TestConsumerOnTwoFollowers$",
		edits: one("internal/collect/inventory.go", " || (kl == value.Absent || !authoritative) && kl2 != value.Found && len(kc) > 1", "")}},
	{[]string{"591#8", "1ma:setting-unnamed"}, "a job with no setting said to drop after nothing", restoration{pkg: pReport, run: "^TestContractDriftSeesEveryRetentionJob$",
		edits: one("internal/report/report.go", "\t\t\tcase byData == byMade:\n", "\t\t\tcase byData && byMade:\n")}},
	{[]string{"591#8", "1ma:paused-one"}, "one paused job of two described", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: one("internal/report/report.go", "\tfor _, j := range js {\n\t\thow", "\tfor _, j := range js[:1] {\n\t\thow")}},
	{[]string{"1h:absent-na"}, "an empty exposition read as nothing exposed", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: []srcEdit{{"internal/source/decoders.go", "\tif len(fam) == 0 {\n", "\tif false {\n"},
			{"internal/source/decoders.go", "\tif !ok {\n\t\tfs.bad(Missing)\n\t\treturn value.Unread(k, value.NotExposed)\n", "\tif !ok {\n\t\treturn value.NA(k, value.NotExposed)\n"}}}},
	{[]string{"1h:absent-na"}, "an unkeyable vector read as no series", restoration{pkg: pCollect, run: "^TestLonghornDisksAreTheNodesOwn$",
		edits: one("internal/source/decoders.go", "\t\t\tv.bad(Shape)\n\t\t\treturn nil\n", "\t\t\tv.bad(Shape)\n\t\t\treturn map[string]vsample{}\n")}},
	// ---- P10 inventory side (session 369)
	{[]string{"e2#78"}, "only a rule file's first YAML document read", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tfor i := 0; ; i++ {\n", "\tfor i := 0; i < 1; i++ {\n")}},
	{[]string{"e4#46", "369e10#1"}, "the template read, not what Helm renders", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/deployed.go", "\trendered, err := engine.Render(c, vals)\n", "\trendered, err := map[string]string{}, error(nil)\n\tfor _, tp := range c.Templates {\n\t\trendered[c.Name()+\"/\"+tp.Name] = string(tp.Data)\n\t}\n\t_, _ = engine.Render, vals\n")}},
	{[]string{"369e10#1"}, "a rule file outside the charts read left out", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tif err := ruleFilesDeployed(root, apps); err != nil {\n", "\tif err := ruleFilesDeployed(root, apps); false && err != nil {\n")}},
	{[]string{"369e10#1"}, "a rule kind read without its API group", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if o.Kind != \"VMRule\" || o.APIVersion != vmruleAPI {", "if o.Kind != \"VMRule\" {")}},
	{[]string{"e2#79"}, "a matcher split by hand on |", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\tnames, ok := finite(t.Simplify())\n", "\tnames, ok := strings.Split(strings.TrimSuffix(strings.TrimPrefix(re, \"(\"), \")\"), \"|\"), t != nil\n")}},
	{[]string{"e2#85", "e2#93"}, "a catalog interval not PostgreSQL's text", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: []srcEdit{{"internal/inventory/inventory.go", "\tif !value.InSet(\"interval\", s) {\n", "\tif false {\n"}}}},
	{[]string{"e2#93"}, "two intervals compared by length alone", restoration{pkg: pReport, run: "^TestDriftBySetting$",
		edits: []srcEdit{{"internal/report/report.go", "\t\t\tcase !value.SameInterval(got.Text, d.Interval.Text):\n", "\t\t\tcase len(got.Text) != len(d.Interval.Text):\n"}}}},
	{[]string{"e4#61"}, "drift compared by a fixed data-age key", restoration{pkg: pReport, run: "^TestDriftBySetting$",
		edits: one("internal/report/report.go", "\t\tkey := d.Setting\n", "\t\tkey := map[string]string{\"retention\": \"drop_after\", \"compression\": \"compress_after\"}[d.Policy]\n")}},
	{[]string{"e4#61"}, "a catalog policy without its setting", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\t\tif !slices.Contains(settings[p.Policy], p.Setting) {\n", "\t\tif false {\n")}},
	{[]string{"e4#71"}, "repeated keys and a trailing document accepted", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\tif err := oneDocument(b, catalogKeys); err != nil {\n", "\tif err := oneDocument(b, catalogKeys); false && err != nil {\n")}},
	{[]string{"e4#71"}, "a missing interval read as null", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: []srcEdit{{"internal/inventory/inventory.go", "\t\tif len(p.Interval) == 0 {\n", "\t\tif false {\n"}, {"internal/inventory/inventory.go", "\tif string(p.Interval) == \"null\" {\n", "\tif string(p.Interval) == \"null\" || len(p.Interval) == 0 {\n"}}}},
	{[]string{"e4#71"}, "two policies of one kind on one table accepted", restoration{pkg: pInv, run: "^TestLoadCatalog$",
		edits: one("internal/inventory/inventory.go", "\t\tif pols[k] {\n", "\t\tif false {\n")}},
	// ---- P12 log scope (session 369, Codex review 345 #9)
	{[]string{"e4#11", "e4#22"}, "the log query not filtered to the register's namespaces", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: one("internal/collect/recipes.go", "`_time:1d namespace:in(%s) | stats", "`_time:1d %.0s| stats")}},
	{[]string{"e4#7", "e4#22"}, "a line from another namespace counted", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\tif !c.inScope(ns) {\n", "\t\tif false && !c.inScope(ns) {\n"}}}},
	{[]string{"e4#3", "e6#3"}, "a declared workload named without running", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\tif !listed || !onlyRunningOwner(c.inv.running[wk]) || w.State != value.Measured {\n", "\t\tif w.State != value.Measured {\n\t\t\t_, _ = listed, onlyRunningOwner\n"}}}},
	// ---- P6 metric attribution (session 369, Codex review 345 #3)
	{[]string{"e4#24"}, "each query evaluated at its own time", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/source/source.go", "\tif f.At != 0 {\n\t\tq += \"&time=\"", "\tif false {\n\t\tq += \"&time=\"")}},
	{[]string{"e4#24"}, "a sample evaluated at another time accepted", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/source/decoders.go", "\t\t} else if f.At != 0 && r.Cmp(big.NewRat(f.At, 1)) != 0 {\n", "\t\t} else if false && r.Cmp(big.NewRat(f.At, 1)) != 0 {\n")}},
	{[]string{"e4#43"}, "the database size a maximum across instances", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: []srcEdit{{"internal/collect/inventory.go", "c.src.PromQL(\"promql:database-size\", c.Cfg.VMBase, sel)", "c.src.PromQL(\"promql:database-size\", c.Cfg.VMBase, \"max(\"+sel+\")\")"},
			{"internal/collect/inventory.go", ",pod=%q}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace, c.Cfg.DB.Pod)", "}`, c.Cfg.DB.Database, c.Cfg.DB.Namespace)"}}}},
	{[]string{"e2#66", "e4#39"}, "a recreated claim's growth from its predecessor's samples", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "\t\t\tcase !own.True():\n\t\t\t\treturn", "\t\t\tcase !own.Known():\n\t\t\t\treturn")}},
	{[]string{"e4#63"}, "node filesystems a maximum by address", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "`node_filesystem_size_bytes{mountpoint=\"/\"}`", "`max by (instance) (node_filesystem_size_bytes{mountpoint=\"/\"})`")}},
	{[]string{"e4#63"}, "two nodes with one address both joined", restoration{pkg: pCollect, run: "^TestMetricAttribution$",
		edits: one("internal/collect/inventory.go", "\t\tif al == value.Found && byAddr[addr] > 1 {\n", "\t\tif false {\n")}},
	// ---- Codex review 369 (session 369)
	{[]string{"369#1"}, "the database accepts any singleton", restoration{pkg: pCollect, run: "^TestDatabaseSeriesIsTheOneAsked$",
		edits: one("internal/collect/inventory.go", "db.Bytes = now.ScalarOf(value.Bytes, asked)", "db.Bytes = now.ScalarOf(value.Bytes, map[string]string{\"datname\": \"\"})")}},
	{[]string{"369#2"}, "a Running pod's containers all running", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\t\t\tif f.Known() && !f.True() && !unsure {\n\t\t\t\t\tcontinue\n\t\t\t\t}\n\t\t\t\truns = f.True()\n", "\t\t\t\truns = true\n\t\t\t\t_ = f\n"}}}},
	{[]string{"369#2"}, "a container name any owner runs is named", restoration{pkg: pCollect, run: "^TestLogScope$",
		edits: []srcEdit{{"internal/collect/recipes.go", "!onlyRunningOwner(c.inv.running[wk])", "len(c.inv.running[wk]) == 0"}}}},
	{[]string{"369#2"}, "rows without a key dropped before the scope check", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\tif !byPod.Whole() {\n", "\tif false {\n"}}}},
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
			{"internal/inventory/inventory.go", "Paused: !*p.Scheduled}", "Paused: p.Scheduled == nil || !*p.Scheduled}"}}}},
	{[]string{"369#6"}, "a live job with both defining settings read", restoration{pkg: pCollect, run: "^TestPolicyWithTwoDefiningSettings$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tdefault:\n\t\t\tfor _, k := range present {\n\t\t\t\tj.Settings[k] = value.UnreadWord(\"interval\", value.Conflict)\n\t\t\t}\n", "\t\tdefault:\n"}}}},
	// ---- Codex review 369 entry 4 (session 369)
	{[]string{"369e4#2"}, "another policy's defining key ignored", restoration{pkg: pCollect, run: "^TestPolicyKeysOneRule$",
		edits: one("internal/collect/inventory.go", "if _, l := set.Get(k); !own[k] && l != value.Absent {", "if _, l := set.Get(k); false && !own[k] && l != value.Absent {")}},
	{[]string{"369e4#2"}, "a repeated defining key counted as absent", restoration{pkg: pCollect, run: "^TestPolicyKeysOneRule$",
		edits: one("internal/collect/inventory.go", "\t\t\tif _, l := set.Get(k); l != value.Absent {\n\t\t\t\tpresent = append(present, k)", "\t\t\tif _, l := set.Get(k); l == value.Found {\n\t\t\t\tpresent = append(present, k)")}},
	{[]string{"369e4#3"}, "empty or separator-holding key parts joined", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/source/ident.go", "if !ok || s == \"\" || strings.Contains(s, \"/\") {", "if !ok {")}},
	{[]string{"369e4#4"}, "a container whose state is not read counted as not running", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\t\tcts[ct] = runs\n", "\t\t\tif runs {\n\t\t\t\tcts[ct] = runs\n\t\t\t}\n"}}}},
	{[]string{"369e4#5"}, "a conflicting log row left out of the total", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\t\tproblem(d, \"logsql:workloads\", source.Ambiguous)\n\t\t\treturn\n", "\t\t\tproblem(d, \"logsql:workloads\", source.Ambiguous)\n\t\t\tcontinue\n"}}}},
	{[]string{"369e4#5"}, "the first metric row taken as the largest", restoration{pkg: pCollect, run: "^TestLogAndRankingEdges$",
		edits: one("internal/collect/recipes.go", "case largest.Known() && n.F() > largest.F():", "case false && largest.Known() && n.F() > largest.F():")}},
	// ---- phase 1m item 2 (session 466): each scalar names its series
	{[]string{"e2#60", "1m:rate-leader"}, "the rate read from any server's series", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: []srcEdit{{"internal/collect/recipes.go", "series := map[string]string{\"stream_name\": name, \"account\": natsAccount, \"server_name\": srv, \"server_id\": sid, \"is_stream_leader\": \"true\"}", "series := map[string]string{\"stream_name\": name, \"account\": natsAccount}"}}}},
	{[]string{"e2#60", "1m:rate-account"}, "the rate read from any account's series", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: one("internal/collect/recipes.go", `map[string]string{"stream_name": name, "account": natsAccount, "server_name": srv, "server_id": sid, "is_stream_leader": "true"}`, `map[string]string{"stream_name": name, "server_name": srv, "server_id": sid, "is_stream_leader": "true"}`)}},
	{[]string{"1m:rate-max"}, "the rate a maximum over servers", restoration{pkg: pCollect, run: "^TestStoreAndRateNameTheirSeries$",
		edits: []srcEdit{{"internal/collect/recipes.go", "c.Cfg.VMBase, \"increase(\"+sel+\"[1d])\"", "c.Cfg.VMBase, \"max(increase(nats_stream_last_seq{stream_name=\\\"\"+name+\"\\\"}[1d]))\""}}}},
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
	{[]string{"345#6", "1m:kind-group"}, "a kind checked without its API group", restoration{pkg: pSource, run: "^TestKubeIdentity$",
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
		edits: []srcEdit{{"internal/collect/inventory.go", "value.Minus(value.Bytes, v.Used, past(d7, 7, held7))", "value.Sum(value.Bytes, v.Used, past(d7, 7, held7))"}}}},
	{[]string{"369#3", "1m:db-growth-added"}, "the database's growth computed by addition", restoration{pkg: pCollect, run: "^TestHealthyValuesByHand$",
		edits: []srcEdit{{"internal/collect/inventory.go", "value.Minus(value.Bytes, db.Bytes, then)", "value.Sum(value.Bytes, db.Bytes, then)"}}}},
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
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\t\tcase !bornOK || !ok || at.Equal(born):\n", "\t\t\tcase !bornOK || (!ok && false) || at.Equal(born):\n"},
			{"internal/collect/recipes.go", "if ran.State == value.NotApplicable && !value.Is(b.OptEnum(\"status.phase\", \"backup.phase\"), \"failed\").True() {", "if false {"}}}},
	{[]string{"345#8", "e4#19", "1m:location-identity"}, "two snapshot objects at one location counted as two", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/recipes.go", "if _, lk := byLoc.Get(l); lk == value.Ambiguous {", "if _, lk := byLoc.Get(l); lk == value.Ambiguous && false {")}},
	{[]string{"345#8", "1m:chunk-window"}, "the chunk-span rate over backfilled history", restoration{pkg: pCollect, run: "^TestRecoveryEvidenceIsThisIncarnations$",
		edits: one("internal/collect/inventory.go", "  and ch.range_end > now() - interval '30 days' and ch.range_end <= now()\n", "")}},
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
		edits: one("internal/source/decoders.go", "if !v.samples[0].kept {", "if !v.samples[0].kept && false {")}},
	{[]string{"466#6", "466#7", "1m:quantity-exponent"}, "a quantity's exponent left to the owner's narrowing parser", restoration{pkg: pSource, run: "^TestWholeNumbersFromTheWireText$",
		edits: one("internal/source/doc.go", "err != nil || e > 64 || e < -64 {", "err != nil || e > 1<<62 {")}},
	{[]string{"466#2", "1m:rate-is-leader"}, "a series no longer the leader's read as the rate", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\"server_id\": sid, \"is_stream_leader\": \"true\"}", "\"server_id\": sid}"}}}},
	{[]string{"466#2", "1m:rate-server-id"}, "a reused server name's series read as the leader's", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\"server_id\": sid, \"is_stream_leader\": \"true\"}", "\"is_stream_leader\": \"true\"}"}}}},
	{[]string{"466#2", "1m:store-pin"}, "a store's reads from different instances", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `return v.PinnedAggregateOf(k, map[string]string{"job": job, "instance": ""}, c.pin(job))`, `return v.AggregateOf(k, map[string]string{"job": job, "instance": ""})`)}},
	{[]string{"466#5", "1m:roster-copies"}, "a roster that disagrees with the servers' copies read as current", restoration{pkg: pCollect, run: "^TestRosterAgreesWithTheCopies$",
		edits: one("internal/collect/inventory.go", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] {", "if (l == value.Found || isLeader[srv.Server]) != holds[srv.Server] && false {")}},
	{[]string{"466#3", "1m:render-caps"}, "rules rendered without the destination's rule APIs", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/deployed.go", "\t}, caps)", "\t}, chartutil.DefaultCapabilities)")}},
	{[]string{"466#3", "1m:render-list"}, "a rendered List's rules skipped", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "\t\to.node, o.doc = n, i+1\n", "\t\to.node, o.doc = n, i+1\n\t\tif strings.HasSuffix(o.Kind, \"List\") {\n\t\t\tcontinue\n\t\t}\n")}},
	{[]string{"466-sweep-R2", "1m:bare-path-local"}, "an absolute path keyed as a remote file", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/source/ident.go", `if strings.HasPrefix(loc, "file://") || strings.HasPrefix(loc, "/") {`, `if strings.HasPrefix(loc, "file://") {`)}},
	{[]string{"466-sweep-R13", "1m:schedule-unread"}, "a schedule not read taken as running", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/collect/recipes.go", "if any := value.Or(suspended...); !any.Known() || any.True() {", "if any := value.Or(suspended...); any.True() {")}},
	{[]string{"466-sweep-R1", "1m:age-fresh-clock"}, "a claim's age from a clock read after the evaluation time", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: one("internal/collect/inventory.go", "return time.Unix(c.src.At, 0).Sub(t).Hours() / 24, true", "_ = time.Unix\n\treturn c.Now().Sub(t).Hours() / 24, true")}},
	{[]string{"466e10#8", "1m:render-items"}, "an object with items but no List kind not expanded", restoration{pkg: pInv, run: "^TestStreamsReadWhatIsDeployed$",
		edits: one("internal/inventory/inventory.go", "if o.Items.Kind != yaml.SequenceNode {", "if o.Items.Kind != yaml.SequenceNode || !strings.HasSuffix(o.Kind, \"List\") {")}},
	{[]string{"466e10#2", "1m:path-alias"}, "file:///a and /a keyed as two files", restoration{pkg: pCollect, run: "^TestSweepSites466$",
		edits: []srcEdit{{"internal/source/ident.go", "path.Clean(strings.TrimPrefix(loc, \"file://\"))", "path.Clean(loc)"}}}},
	{[]string{"466e10#5", "1m:flag-pin"}, "a store's flag from another instance than its size", restoration{pkg: pCollect, run: "^TestSeriesBoundToTheVerifiedSource$",
		edits: one("internal/collect/recipes.go", `v.PinnedOneLabelOf("value", "duration-flag", map[string]string{"name": "retentionPeriod", "job": job}, c.pin(job))`, `v.OneLabelOf("value", "duration-flag", map[string]string{"name": "retentionPeriod", "job": job})`)}},
	{[]string{"466e10#6", "1m:one-replica-copies"}, "a one-replica stream held by two servers read as one replica", restoration{pkg: pCollect, run: "^TestOneReplicaHeldByOneServer$",
		edits: one("internal/collect/inventory.go", "\t\t\tif len(copies) != 1 {\n", "\t\t\tif false {\n")}},
	{[]string{"466e10#7", "1m:keyed-exact"}, "a keyed count read from the float its text rounded to", restoration{pkg: pSource, run: "^TestWholeNumbersFromTheWireText$",
		edits: one("internal/source/read.go", "\t\tif !x.kept {\n", "\t\tif false {\n")}},
	// ---- Codex review 369 entry 10 (session 369)
	{[]string{"369e10#3"}, "phase Unknown skipped", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/inventory.go", "unsure := !phase.Known() || value.Is(phase, \"Unknown\").True()", "unsure := !phase.Known()")}},
	{[]string{"369e10#3"}, "a status outside the spec dropped", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\t\tif _, l := spec.Get(ct); l == value.Absent {\n", "\t\t\tif _, l := spec.Get(ct); false && l == value.Absent {\n"}}}},
	{[]string{"369e10#4"}, "ranking rows not identified", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/recipes.go", "\t\tcase !identified:\n", "\t\tcase false && !identified:\n")}},
	{[]string{"369e10#5"}, "refresh keys foreign to compression", restoration{pkg: pCollect, run: "^TestRound3Edges$",
		edits: one("internal/collect/inventory.go", "for _, p := range []string{\"retention\", \"compression\"} {", "for _, p := range []string{\"retention\", \"compression\", \"refresh\"} {")}},
	// ---- phase 1ma item 2: ranking
	{[]string{"1ma:pvc-two-kubelets"}, "a claim's use a maximum over kubelets", restoration{pkg: pCollect, run: "^TestTwoKubeletsForOneClaim$",
		edits: []srcEdit{{"internal/collect/inventory.go", "`kubelet_volume_stats_used_bytes{job=\"kubelet\"}`+offset)", "`max by (job, namespace, persistentvolumeclaim) (kubelet_volume_stats_used_bytes{job=\"kubelet\"}`+offset+`)`)"}}}},
	{[]string{"1ma:disk-missing"}, "a disk without a sample left out of the node's total", restoration{pkg: pCollect, run: "^TestLonghornDisksAreTheNodesOwn$",
		edits: []srcEdit{{"internal/source/bind.go", "\t\t\treturn value.Unread(value.Bytes, value.Partial)\n\t\t}\n\t\tparts", "\t\t\tcontinue\n\t\t}\n\t\tparts"}, {"internal/source/bind.go", "\tif n != len(disks) {\n", "\tif n > len(disks) {\n"}}}},
	{[]string{"1ma:disk-unlisted"}, "a sample of a disk the node does not list ignored", restoration{pkg: pCollect, run: "^TestLonghornDisksAreTheNodesOwn$",
		edits: []srcEdit{{"internal/source/bind.go", "\tif n != len(disks) {\n", "\tif false {\n"}}}},
	{[]string{"1ma:images-cap"}, "fifty images read as the node's count", restoration{pkg: pCollect, run: "^TestImageListAtTheKubeletsCap$",
		edits: []srcEdit{{"internal/collect/inventory.go", "whole && len(imgs) > 0 && len(imgs) < kubeletImages", "whole"}}}},
	{[]string{"1ma:jsz-whole"}, "a stream list shorter than the server's count read as whole", restoration{pkg: pCollect, run: "^TestStreamListIsTheServersWhole$",
		edits: []srcEdit{{"internal/source/ident.go", "\tif !streamsWhole(d) {\n", "\tif !streamsWhole(d) && false {\n"}}}},
	{[]string{"1ma:jsz-accounts"}, "an empty stream list beside other accounts' streams read as none", restoration{pkg: pSource, run: "^TestStreamsWhole$",
		edits: []srcEdit{{"internal/source/bind.go", "int64(len(accts.Keys())) == accounts && n == total", "accounts > 0 && n <= total && (n > 0 || total == 0)"}}}},
	{[]string{"1ma:follower-consumer"}, "only the leader's own consumers listed", restoration{pkg: pCollect, run: "^TestConsumerOnOneFollower$",
		edits: []srcEdit{{"internal/collect/inventory.go", "range append([]*source.Index{mine}, kidx...)", "range []*source.Index{mine}"}}}},
	{[]string{"1ma:subjects"}, "absent subjects read as none", restoration{pkg: pCollect, run: "^TestSubjectsAbsentIsNotNone$",
		edits: []srcEdit{{"internal/source/bind.go", "\tif !d.has(\"config.subjects\") && !d.has(\"config.mirror\")", "\tif false && !d.has(\"config.mirror\")"}}}},
	{[]string{"1ma:family-absent"}, "a metric not in the exposition read as nothing to count", restoration{pkg: pSource, run: "^TestFamiliesAbsentIsNotRead$",
		edits: []srcEdit{{"internal/source/decoders.go", "\tif !ok {\n\t\tfs.bad(Missing)\n\t\treturn value.Unread(k, value.NotExposed)\n", "\tif !ok {\n\t\treturn value.NA(k, value.NotExposed)\n"}}}},
	{[]string{"1ma:family-label"}, "a metric split by another label summed", restoration{pkg: pSource, run: "^TestFamiliesSumNamesItsLabel$",
		edits: []srcEdit{{"internal/source/decoders.go", "if by == \"\" && len(m.Label) != 0 || by != \"\" && (len(m.Label) != 1 || m.Label[0].GetName() != by) {", "if by != \"\" && len(m.Label) == 0 {"}}}},
	{[]string{"1ma:log-cut"}, "a log answer cut at its bound summed as whole", restoration{pkg: pCollect, run: "^TestLogTotalIsOfEveryPod$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\tif len(lines) > maxLogRows {\n", "\tif false {\n"}}}},
	{[]string{"e4#44"}, "a partitioned table sized by its empty parent", restoration{pkg: pCollect, run: "^TestPartitionedParentIsItsPartitions$",
		edits: one("internal/collect/inventory.go", "            when c.relkind = 'p' then (select sum(pg_total_relation_size(t.relid))::bigint from pg_partition_tree(c.oid) t)\n", "")}},
	{[]string{"e2#67"}, "any withheld stream standing in for a vanished one", restoration{pkg: pCmd, run: "^TestVanished$",
		edits: one("cmd/data-register/main.go", "if !ok[s] && !holds(value.NStream, s) {", "if !ok[s] && !ok[\"\"] {")}},
	// ---- phase 1ma: a primitive at the site its finding names
	{[]string{"e2#32"}, "a disk's capacity read by overwrite", restoration{pkg: pCollect, run: "^TestLonghornDisksAreTheNodesOwn$",
		edits: []srcEdit{{"internal/source/decoders.go", "\t\tif _, seen := out[k]; seen || dup[k] {\n\t\t\tv.bad(Ambiguous)\n\t\t\tdup[k] = true\n\t\t\tdelete(out, k)\n\t\t\tcontinue\n\t\t}\n", "\t\t_ = dup\n"}}}},
	{[]string{"e4#6"}, "a primary the selector does not match", restoration{pkg: pCollect, run: "^TestPrimaryIsTheObjectAsked$",
		edits: []srcEdit{{"internal/source/ident.go", "\t\t\t\tif labels[k] != v {\n", "\t\t\t\tif false && labels[k] != v {\n"}}}},
	{[]string{"e4#9"}, "another pod under the primary's name after the run", restoration{pkg: pCollect, run: "^TestPrimaryIsTheObjectAsked$",
		edits: []srcEdit{{"internal/collect/collect.go", "after.uid != before.uid", "false"}}}},
	{[]string{"e4#28"}, "a read that takes an object of any kind", restoration{pkg: pCollect, run: "^TestEveryKubeReadChecksTheKind$",
		edits: []srcEdit{{"internal/source/ident.go", "case o.kind != r.Kind || o.group != r.Group:", "case o.group != r.Group:"}}}},
	{[]string{"e4#8"}, "a volume bound to another claim", restoration{pkg: pCollect, run: "^TestLonghornFiguresOfTheBoundVolume$",
		edits: []srcEdit{{"internal/source/ident.go", "\tif rns != c.ns || rn != c.name || ru != c.uid {\n", "\tif rns != c.ns || rn != c.name || ru == \"\" {\n"}}}},
	{[]string{"e4#50"}, "a contradictory owner read as another's Job", restoration{pkg: pCollect, run: "^TestLatestRunNeedsItsOwner$",
		edits: []srcEdit{{"internal/source/ident.go", "\tif r.Kind != o.kind || r.Name != o.name || cns != o.ns {\n\t\treturn value.Unread(value.Flag, value.Conflict)\n", "\tif r.Kind != o.kind || r.Name != o.name || cns != o.ns {\n\t\treturn value.Bool(false)\n"}}}},
	{[]string{"e4#23"}, "the first of two rows of one aggregate", restoration{pkg: pCollect, run: "^TestTwoRowsOfOneKey$",
		edits: []srcEdit{{"internal/source/ident.go", "\tcase len(ds) > 1:\n\t\treturn nil, value.Ambiguous\n", "\tcase len(ds) > 1:\n\t\treturn ds[0], value.Found\n"}}}},
	{[]string{"e4#56"}, "the first of two rows of one relation", restoration{pkg: pCollect, run: "^TestTwoRowsOfOneKey$",
		edits: []srcEdit{{"internal/snapshot/snapshot.go", "\t}\n\treturn nil, value.Ambiguous\n", "\t}\n\treturn xs[0], value.Found\n"}, {"internal/source/ident.go", "\tcase len(ds) > 1:\n\t\treturn nil, value.Ambiguous\n", "\tcase len(ds) > 1:\n\t\treturn ds[0], value.Found\n"}}}},
	{[]string{"e2#54"}, "a condition whose status is Unknown read as False", restoration{pkg: pCollect, run: "^TestArchivingUnknownIsNotFailure$",
		edits: []srcEdit{{"internal/source/ident.go", "\tcase \"Unknown\":\n\t\treturn value.Unread(value.Flag, value.Indeterminate)\n", "\tcase \"Unknown\":\n\t\treturn value.Bool(false)\n"}}}},
	{[]string{"e2#30"}, "the first of two rows read as the answer", restoration{pkg: pCollect, run: "^TestSingleRowQuestions$",
		edits: []srcEdit{{"internal/source/read.go", "\tif len(es) != 1 {\n", "\tif len(es) == 0 {\n"}}}},
	{[]string{"e4#74"}, "an empty single-row answer without a problem", restoration{pkg: pCollect, run: "^TestSingleRowQuestions$",
		edits: []srcEdit{{"internal/source/read.go", "\t\td.fail(d.path, \"not exactly one row\")\n", ""}}}},
	{[]string{"e2#45"}, "a Backup that ran and has no phase read as not started", restoration{pkg: pCollect, run: "^TestBackupWithoutAPhase$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\t\tif ph.State == value.NotApplicable && (b.", "\t\t\tif false && (b."}}}},
	{[]string{"e2#70"}, "no time limit on a statement", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: []srcEdit{{"internal/source/sql.go", " -c statement_timeout=30000", ""}}}},
	{[]string{"e4#42"}, "a table replaced under its name scanned", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: []srcEdit{{"internal/source/sql.go", "::regclass and c.oid = \" + Literal(oid) + \"::oid and c.relkind", "::regclass and \" + Literal(oid) + \" <> '' and c.relkind"}}}},
	{[]string{"e4#13"}, "a scan without the target's lock", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: []srcEdit{{"internal/source/sql.go", "\t\tstmt += \"lock table \" + QuoteIdent(g.Target).quoted + \" in access share mode; \"\n", ""}}}},
	{[]string{"e4#10"}, "a bracket blind to the target's partitions", restoration{pkg: pSource, run: "^TestQueryGuardHolds$",
		edits: []srcEdit{{"internal/source/sql.go", "`::regclass::oid union select i.inhrelid from pg_catalog.pg_inherits i join t on i.inhparent = t.relid) `", "`::regclass::oid) `"}}}},
	// ---- phase 1ma item 3: what the stricter oracle found
	{[]string{"1ma:sql-column"}, "a column an SQL row lacks read as null", restoration{pkg: pSource, run: "^TestSQLColumnAbsentIsNotNull$",
		edits: []srcEdit{{"internal/source/doc.go", "return nil, full, false, !has && d.s.rows", "return nil, full, false, false"}}}},
	{[]string{"e2#51", "1ma:consumer-config"}, "a consumer without its config read as ephemeral, taking everything", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tkk.At(\"config\")\n", ""}}}},
	{[]string{"1ma:pv-source"}, "a volume with no source read as not Longhorn's", restoration{pkg: pSource, run: "^TestOnHost$",
		edits: []srcEdit{{"internal/source/ident.go", "\t\tif h := OnHost(pv); !h.True() {\n", "\t\tif false {\n"}}}},
	{[]string{"1ma:local-by-class"}, "a node's filesystem read as a volume whose claim names no class", restoration{pkg: pCollect, run: "^TestVolumeSaysWhatItIs$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\t\tnominal = source.OnHost(pv)\n", "\t\t\t_ = pv\n"}, {"internal/collect/inventory.go", "\t\t\tnominal = value.Unread(value.Flag, value.Missing)\n", "\t\t\tnominal = value.Bool(false)\n"}}}},
	{[]string{"1ma:bound-no-volume"}, "a bound claim that names no volume read as having none", restoration{pkg: pCollect, run: "^TestVolumeSaysWhatItIs$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tpvc.Fail(\"spec.volumeName\", \"a claim that is not pending names no volume\")\n\t\treturn all(value.Missing, false)\n", "\t\treturn all(\"\", true)\n"}}}},
	{[]string{"1ma:replica-current"}, "a replica that does not say it is current read as behind", restoration{pkg: pCollect, run: "^TestFaultInjection$",
		edits: []srcEdit{{"internal/collect/inventory.go", "value.And(r.Flag(\"current\"), value.Not", "value.And(r.OptFlag(\"current\", false), value.Not"}}}},
	{[]string{"1ma:hypertable-twice"}, "two chunk rows of one hypertable passed over", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tif l != value.Found {\n\t\t\treturn fmt.Errorf(\"%s: a hypertable has", "\t\tif l != value.Found {\n\t\t\tcontinue\n\t\t}\n\t\tif false {\n\t\t\treturn fmt.Errorf(\"%s: a hypertable has"}}}},
	{[]string{"1ma:hypertable-unknown"}, "a chunk row of a hypertable the catalog lacks passed over", restoration{pkg: pCollect, run: "^TestGenerator$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tif l != value.Found {\n\t\t\treturn fmt.Errorf(\"%s: a row names", "\t\tif l != value.Found {\n\t\t\tcontinue\n\t\t}\n\t\tif false {\n\t\t\treturn fmt.Errorf(\"%s: a row names"}}}},
	// ---- phase 1ma item 2: readiness
	{[]string{"1ma:init-containers"}, "init containers not read", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t{\"spec.initContainers\", \"status.initContainerStatuses\"},\n", ""}}}},
	{[]string{"1ma:ephemeral-containers"}, "ephemeral containers not read", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t{\"spec.ephemeralContainers\", \"status.ephemeralContainerStatuses\"},\n", ""}}}},
	{[]string{"1ma:ready-is-not-running"}, "the ready flag read as running", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/collect/inventory.go", "f := s.Running()", "f := s.Flag(\"ready\")"}}}},
	{[]string{"1ma:pending"}, "a Pending pod runs nothing", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/collect/inventory.go", "value.Is(phase, \"Pending\").True() && value.Not(pod.NonEmpty(\"spec.nodeName\")).True()", "value.Is(phase, \"Pending\").True()"}}}},
	{[]string{"1ma:unscheduled"}, "a pod no node has taken may run", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/collect/inventory.go", "if value.Is(phase, \"Pending\").True() && value.Not(pod.NonEmpty(\"spec.nodeName\")).True() {", "if false {"}}}},
	{[]string{"1ma:two-states"}, "a container with two states is one of them", restoration{pkg: pCollect, run: "^TestContainerRunsByItsState$",
		edits: []srcEdit{{"internal/source/bind.go", "case !run && wait != term:", "case !run && (wait || term):"}}}},
	// ---- phase 1ma item 2: attribution
	{[]string{"1ma:db-young"}, "a new volume's database given its predecessor's size", restoration{pkg: pCollect, run: "^TestDatabaseGrowthIsThisVolumes$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t\tcase !own.True():\n\t\t\tthen", "\t\tcase !own.Known():\n\t\t\tthen"}}}},
	{[]string{"1ma:history"}, "no volume sample read as no history", restoration{pkg: pCollect, run: "^TestNoVolumeSampleIsNotNoHistory$",
		edits: []srcEdit{{"internal/collect/inventory.go", "return value.When(reach, get(", "return value.When(value.And(reach, value.Bool(len(m) > 0)), get("}}}},
	{[]string{"1ma:root-device"}, "another filesystem's free space beside the root's size", restoration{pkg: pCollect, run: "^TestRootFilesystemIsOne$",
		edits: []srcEdit{{"internal/source/bind.go", "if x.labels[l] == \"\" || x.labels[l] != y.labels[l] {", "if x.labels[l] != y.labels[l] && false {"}}}},
	{[]string{"1ma:keyed-want"}, "a keyed read without the selector's labels checked", restoration{pkg: pCollect, run: "^TestRootFilesystemIsOne$",
		edits: []srcEdit{{"internal/source/bind.go", "\t\tif !v.carries(i, want) {\n", "\t\tif !v.carries(i, want) && false {\n"}}}},
	{[]string{"1ma:service"}, "any endpoint of the store's Service accepted", restoration{pkg: pCollect, run: "^TestDirectReadsReachTheStoresPod$",
		edits: []srcEdit{{"internal/source/bind.go", "return value.Bool(n == 1 && mine && p.uid != \"\")", "return value.Bool(mine && p.uid != \"\")"}}}},
	{[]string{"1ma:service-uid"}, "the endpoint's pod not compared", restoration{pkg: pCollect, run: "^TestDirectReadsReachTheStoresPod$",
		edits: []srcEdit{{"internal/source/bind.go", "mine = uid == p.uid && ip == p.ip", "mine = uid != \"\" && ip == p.ip"}}}},
	{[]string{"1ma:service-ip"}, "the endpoint's address not compared", restoration{pkg: pCollect, run: "^TestDirectReadsReachTheStoresPod$",
		edits: []srcEdit{{"internal/source/bind.go", "mine = uid == p.uid && ip == p.ip", "mine = uid == p.uid && ip != \"\""}}}},
	{[]string{"1ma:service-ready"}, "an endpoint not ready accepted", restoration{pkg: pCollect, run: "^TestDirectReadsReachTheStoresPod$",
		edits: []srcEdit{{"internal/source/bind.go", "range s.OptItems(\"addresses\") {", "range append(s.OptItems(\"addresses\"), s.OptItems(\"notReadyAddresses\")...) {"}}}},
	{[]string{"1ma:pin"}, "the first instance to answer taken as the store", restoration{pkg: pCollect, run: "^TestStoreMetricsAreTheClaimsPods$",
		edits: []srcEdit{{"internal/source/bind.go", "return &Pin{instance: net.JoinHostPort(p.ip, strconv.Itoa(port)), set: true}", "return &Pin{instance: net.JoinHostPort(p.ip, strconv.Itoa(port))}"}}}},
	{[]string{"466e10#3"}, "a rate over part of the day (no series a day ago)", restoration{pkg: pCollect, run: "^TestStreamRateIsAWholeDays$",
		edits: []srcEdit{{"internal/collect/recipes.go", "value.And(at(\"promql:stream-seq\", \"\"), at(\"promql:stream-seq-1d\", \" offset 1d\"), c.reaches(c.inv.made[name], 1))", "at(\"promql:stream-seq\", \"\")"}}}},
	{[]string{"466e10#3"}, "a rate over part of the day (no series now)", restoration{pkg: pCollect, run: "^TestStreamRateIsAWholeDays$",
		edits: []srcEdit{{"internal/collect/recipes.go", "value.And(at(\"promql:stream-seq\", \"\"), at(\"promql:stream-seq-1d\", \" offset 1d\"), c.reaches(c.inv.made[name], 1))", "at(\"promql:stream-seq-1d\", \" offset 1d\")"}}}},
	{[]string{"466e10#2"}, "a Backup judged by when it was made, not when it ran", restoration{pkg: pCollect, run: "^TestBackupIsOfTheClusterItRanOn$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\t\tif ran.State == value.NotApplicable {\n\t\t\t\tat, ok = made.Time()\n\t\t\t}\n", "\t\t\tat, ok = made.Time()\n"}}}},
	{[]string{"1ma:backup-pending"}, "a Backup yet to run left out", restoration{pkg: pCollect, run: "^TestBackupIsOfTheClusterItRanOn$",
		edits: []srcEdit{{"internal/collect/recipes.go", "if ran.State == value.NotApplicable && !value.Is(b.OptEnum(\"status.phase\", \"backup.phase\"), \"failed\").True() {", "if false {"}}}},
	{[]string{"1ma:backup-id"}, "one backup listed by two objects counted twice", restoration{pkg: pCollect, run: "^TestBackupIsOfTheClusterItRanOn$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\tif len(ids.Keys()) != len(done) {\n", "\t\tif len(ids.Keys()) != len(done) && false {\n"}}}},
	{[]string{"1ma:schedule-owner"}, "an earlier Cluster's schedule read as this one's", restoration{pkg: pCollect, run: "^TestScheduleOfAnEarlierCluster$",
		edits: []srcEdit{{"internal/collect/recipes.go", "value.And(value.Not(source.OfEarlier(sb, cl)), ", "value.And("}}}},
	{[]string{"1ma:snapshot-path"}, "one snapshot file by two paths counted twice", restoration{pkg: pCollect, run: "^TestOneSnapshotTwoSpellings$",
		edits: []srcEdit{{"internal/source/ident.go", "path.Clean(strings.TrimPrefix(loc, \"file://\"))", "strings.TrimPrefix(loc, \"file://\")+path.Clean(\"\")"}}}},
	{[]string{"1ma:endpoint"}, "an S3 endpoint compared as written", restoration{pkg: pCollect, run: "^TestOneSnapshotTwoSpellings$",
		edits: []srcEdit{{"internal/source/ident.go", "\thost, ok2 := endpoint(ep)\n", "\thost, ok2 := ep, endpoint != nil\n"}}}},
	// ---- phase 1ma item 2: policy
	{[]string{"1ma:second-job"}, "a second live job not seen", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: []srcEdit{{"internal/report/report.go", "\t\tfor _, j := range on.running {\n\t\t\tgot, ok := j.Settings[key]\n", "\t\tfor _, j := range on.running[:min(1, len(on.running))] {\n\t\t\tgot, ok := j.Settings[key]\n"}}}},
	{[]string{"1ma:undeclared"}, "a live policy nothing declares not listed", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: []srcEdit{{"internal/report/report.go", "\tfor _, j := range jobs {\n\t\tif p := j.Policy.Text;", "\tfor _, j := range jobs[:0] {\n\t\tif p := j.Policy.Text;"}}}},
	{[]string{"1ma:pause-unread"}, "a pause not read taken as running", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: []srcEdit{{"internal/report/report.go", "\t\t\ton.unread = append(on.unread, j)\n", "\t\t\ton.running = append(on.running, j)\n"}}}},
	{[]string{"1ma:created-before"}, "a contract's retention not compared with a job by creation age", restoration{pkg: pReport, run: "^TestContractDriftSeesEveryRetentionJob$",
		edits: []srcEdit{{"internal/report/report.go", "\t\t\tcase byMade:\n", "\t\t\tcase byMade && !byMade:\n"}}}},
	{[]string{"1ma:contract-second-job"}, "a contract compared with one retention job of two", restoration{pkg: pReport, run: "^TestContractDriftSeesEveryRetentionJob$",
		edits: []srcEdit{{"internal/report/report.go", "\t\tfor _, j := range on.running {\n\t\t\tafter, byData", "\t\tfor _, j := range on.running[:min(1, len(on.running))] {\n\t\t\tafter, byData"}}}},
	{[]string{"1ma:setting-number"}, "an integer setting read as unbounded", restoration{pkg: pCollect, run: "^TestPolicySettingKinds$",
		edits: []srcEdit{{"internal/source/read.go", "case t == \"null\" && mayBeOpen:", "case (t == \"null\" || t == \"number\") && mayBeOpen:"}}}},
	{[]string{"1ma:setting-invalid"}, "text that is no interval read as unbounded", restoration{pkg: pCollect, run: "^TestPolicySettingKinds$",
		edits: []srcEdit{{"internal/source/read.go", "case t == \"null\" && mayBeOpen:", "case (t == \"null\" || d.null(text)) && mayBeOpen:"}}}},
	// ---- phase 1ma item 2: log scope
	{[]string{"1ma:gone-pod"}, "a gone pod's lines named by the name's present holder", restoration{pkg: pCollect, run: "^TestLogLineOfAPodThatIsGone$",
		edits: []srcEdit{{"internal/collect/recipes.go", "if !listed || !only", "if (!listed && false) || !only"}}}},
	{[]string{"1ma:empty-log"}, "an empty log answer with containers running accepted", restoration{pkg: pCollect, run: "^TestEmptyLogAnswerWithPodsRunning$",
		edits: []srcEdit{{"internal/collect/recipes.go", "\t\tproblem(d, \"logsql:workloads\", source.Empty)\n", ""}}}},
	// ---- phase 1ma item 2: numeric
	{[]string{"1ma:float-text"}, "a number the float rounds read", restoration{pkg: pSource, run: "^TestNumbersKeepTheirText$",
		edits: []srcEdit{{"internal/source/doc.go", "\tf, ok := value.Keeps(r)\n\tif !ok {\n\t\td.fail(full, \"more digits", "\tf, ok := value.Keeps(r)\n\tif false {\n\t\td.fail(full, \"more digits"}}}},
	{[]string{"1ma:cap"}, "a limit scaled through a float", restoration{pkg: pSource, run: "^TestNumbersKeepTheirText$",
		edits: []srcEdit{{"internal/source/read.go", "\tf, ok := value.Keeps(big.NewRat(n, per))\n", "\tf, ok := float64(n)/float64(per), true\n\t_ = big.NewRat\n"}}}},
	{[]string{"1ma:num-text"}, "a count parsed through a float", restoration{pkg: pSource, run: "^TestNumbersKeepTheirText$",
		edits: []srcEdit{{"internal/source/read.go", "if err != nil || n < 0 || !kept {", "if err != nil || n < 0 || !kept && false {"}}}},
	{[]string{"1ma:family-sum"}, "an exposition summed in floats", restoration{pkg: pSource, run: "^TestFamiliesSumIsExact$",
		edits: []srcEdit{{"internal/source/decoders.go", "\tif (k == value.Count || k == value.Bytes) && !kept {\n", "\tif false && !kept {\n"}}}},
	{[]string{"1ma:sum"}, "a sum past what a float adds", restoration{pkg: pValue, run: "^TestSumPastAFloat$",
		edits: []srcEdit{{"internal/value/value.go", "if (k == Count || k == Bytes) && total >= MaxExact {", "if false {"}}}},
	{[]string{"1ma:unix-time"}, "seconds out of range made a time", restoration{pkg: pValue, run: "^TestUnixTime$",
		edits: []srcEdit{{"internal/value/value.go", "\tif sec <= 0 || sec >= 1<<33 {\n", "\tif false {\n"}}}},
	{[]string{"1ma:parse-bytes"}, "a contract's bytes through a float", restoration{pkg: pContract, run: "^TestContractNumbersAreExact$",
		edits: []srcEdit{{"internal/contract/claims.go", "\treturn value.Keeps(n.Mul(n, new(big.Rat).SetInt64(mult)))\n", "\tf, _ := n.Mul(n, new(big.Rat).SetInt64(mult)).Float64()\n\treturn f, true\n"}}}},
	{[]string{"1ma:contract-seconds"}, "a contract's duration through a float", restoration{pkg: pContract, run: "^TestContractNumbersAreExact$",
		edits: []srcEdit{{"internal/contract/claims.go", "\tsec, ok = value.Keeps(n.Mul(n, new(big.Rat).SetInt64(per)))\n\treturn sec, false, ok\n", "\tsec, _ = n.Mul(n, new(big.Rat).SetInt64(per)).Float64()\n\treturn sec, false, true\n"}}}},
	{[]string{"1ma:nan-flag"}, "NaN a retention", restoration{pkg: pValue, run: "^TestRetentionFlagIsANumber$",
		edits: []srcEdit{{"internal/value/names.go", "if err != nil || math.IsNaN(months) || months", "if err != nil || months"}, {"internal/value/names.go", "\t\tif math.IsNaN(months) || months", "\t\tif months"}, {"internal/value/names.go", "\t\"math\"\n", ""}}}},
	{[]string{"1ma:month"}, "a month compared as 30 days", restoration{pkg: pReport, run: "^TestDriftSeesEveryLiveJob$",
		edits: []srcEdit{{"internal/value/interval.go", "return ok1 && ok2 && x.months == y.months && x.whole() == y.whole()", "return ok1 && ok2 && (30*x.months+x.days)*microsDay+x.micros == (30*y.months+y.days)*microsDay+y.micros"}}}},
	{[]string{"1ma:interval-text"}, "any text of an interval's shape a member", restoration{pkg: pValue, run: "^TestIntervalIsPostgresText$",
		edits: []srcEdit{{"internal/value/interval.go", "\treturn v, v.text() == s\n", "\treturn v, true\n"}}}},
	{[]string{"1ma:months-schedule"}, "a schedule in months read as exact seconds", restoration{pkg: pCollect, run: "^TestScheduleInMonthsIsAnEstimate$",
		edits: []srcEdit{{"internal/collect/inventory.go", "\t} else if months.True() {\n", "\t} else if false {\n"}}}},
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
