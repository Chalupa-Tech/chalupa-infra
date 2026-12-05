// Package inventory finds the datasets this repository itself declares:
// tables and views created by the TimescaleDB chart's SQL, and NATS
// streams named by the alert rules. The CI check requires a contract for
// each.
package inventory

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// SQLSources are the files, relative to the repo root, whose SQL creates
// relations in the market database.
var SQLSources = []string{
	"k8s/apps/schwab/timescaledb/migrations/*.sql",
	"k8s/apps/schwab/timescaledb/templates/configmap-init-sql.yaml",
	"k8s/apps/schwab/timescaledb/files/migrate.sh",
	// CloudNativePG runs this one at bootstrap (postInitApplicationSQLRefs).
	"k8s/apps/schwab/timescaledb/templates/external-secret.yaml",
	// and the Cluster's inline bootstrap SQL (postInit*SQL).
	"k8s/apps/schwab/timescaledb/templates/cluster.yaml",
}

// AlertRuleSources name streams through `stream_name="..."` matchers.
var AlertRuleSources = []string{
	"k8s/platform/observability/templates/alert-rules.yaml",
}

var (
	// PostgreSQL's lexer takes every non-ASCII character as an identifier
	// character, combining marks included.
	ident      = `(?:"(?:[^"]|"")+"|[A-Za-z_\x{80}-\x{10FFFF}][A-Za-z0-9_$\x{80}-\x{10FFFF}]*)`
	createRel  = regexp.MustCompile(`(?i)\bcreate\s+(?:or\s+replace\s+)?(?:unlogged\s+)?(?:materialized\s+|recursive\s+)?(?:table|view)\s+(?:if\s+not\s+exists\s+)?(` + ident + `(?:\s*\.\s*` + ident + `)?)`)
	identPart  = regexp.MustCompile(ident)
	selectInto = regexp.MustCompile(`(?is)\bselect\b([^;]*?)\binto\s+((?:temporary|temp)\s+)?(?:unlogged\s+)?(?:table\s+)?(` + ident + `(?:\s*\.\s*` + ident + `)?)`)
	renameRel  = regexp.MustCompile(`(?i)\balter\s+(?:table|view|materialized\s+view)\s+(?:if\s+exists\s+)?(?:only\s+)?(` + ident + `(?:\s*\.\s*` + ident + `)?)\s+(rename\s+to|set\s+schema)\s+(` + ident + `)`)
	streamName = regexp.MustCompile(`stream_name\s*=\s*"([A-Za-z0-9_-]+)"`)
)

// Relations returns schema.name -> the first file that creates it.
func Relations(root string) (map[string]string, error) {
	out := map[string]string{}
	files, err := sqlFiles(root, SQLSources)
	if err != nil {
		return nil, err
	}
	{
		for _, f := range files {
			b, err := os.ReadFile(f)
			if err != nil {
				return nil, err
			}
			rel, _ := filepath.Rel(root, f)
			for _, n := range CreatedRelations(string(b)) {
				if _, ok := out[n]; !ok {
					out[n] = rel
				}
			}
		}
	}
	return out, nil
}

// CreatedRelations parses CREATE TABLE / VIEW / MATERIALIZED VIEW names
// from SQL text, comments removed, as lower-case schema.name.
func CreatedRelations(sql string) []string {
	var names []string
	text := StripComments(sql)
	for _, ix := range createRel.FindAllStringSubmatchIndex(text, -1) {
		names = append(names, qualify(text[ix[2]:ix[3]], defaultSchema(text, ix[0])))
	}
	// SELECT ... INTO name creates a table at top level; inside a function
	// body it assigns a variable, so bodies and literals are blanked first.
	top := topLevel(sql)
	for _, ix := range selectInto.FindAllStringSubmatchIndex(top, -1) {
		if ix[4] >= 0 || insertOrMerge(top[ix[2]:ix[3]]) {
			continue
		}
		names = append(names, qualify(top[ix[6]:ix[7]], defaultSchema(top, ix[0])))
	}
	// A rename or a schema move makes a new name to cover; the old name's
	// contract then fails collect, which no longer finds it.
	for _, ix := range renameRel.FindAllStringSubmatchIndex(text, -1) {
		m := []string{"", text[ix[2]:ix[3]], text[ix[4]:ix[5]], text[ix[6]:ix[7]]}
		src := identPart.FindAllString(m[1], -1)
		schema, name := quoted(defaultSchema(text, ix[0])), src[len(src)-1]
		if len(src) == 2 {
			schema = src[0]
		}
		if strings.HasPrefix(strings.ToLower(m[2]), "rename") {
			name = m[3]
		} else {
			schema = m[3]
		}
		names = append(names, schema+"."+name)
	}
	var out []string
	for _, n := range names {
		parts := identPart.FindAllString(n, -1)
		for i, p := range parts {
			parts[i] = normIdent(p)
		}
		if len(parts) == 1 {
			parts = append([]string{"public"}, parts...)
		}
		out = append(out, strings.Join(parts, "."))
	}
	return out
}

// insertOrMerge says whether the text between SELECT and INTO ends with the
// INSERT or MERGE keyword (INSERT INTO t ... SELECT), not a column alias
// such as last_insert or AS insert.
func insertOrMerge(before string) bool {
	w := strings.FieldsFunc(strings.ToLower(before), func(r rune) bool { return !identRune(r) })
	if len(w) == 0 {
		return false
	}
	last := w[len(w)-1]
	if last != "insert" && last != "merge" {
		return false
	}
	return len(w) < 2 || w[len(w)-2] != "as"
}

var createSchema = regexp.MustCompile(`(?i)(?:^|;)\s*create\s+schema\s+(?:if\s+not\s+exists\s+)?(?:authorization\s+)?(` + ident + `)`)

var setSearchPath = regexp.MustCompile(`(?i)(?:^|;)\s*set\s+(?:local\s+|session\s+)?search_path\s*(?:=|to)\s*([^;]*)`)

// defaultSchema is the schema an unqualified CREATE at pos goes to: the
// first schema of the last SET search_path before it ("$user" and pg_temp
// skipped), or public.
func defaultSchema(text string, pos int) string {
	// A CREATE inside a CREATE SCHEMA statement goes to the new schema.
	for _, ix := range createSchema.FindAllStringSubmatchIndex(text[:pos], -1) {
		if !strings.Contains(text[ix[1]:pos], ";") {
			return normIdent(text[ix[2]:ix[3]])
		}
	}
	schema := "public"
	for _, ix := range setSearchPath.FindAllStringSubmatchIndex(text[:pos], -1) {
		schema = "public"
		for _, p := range strings.Split(text[ix[2]:ix[3]], ",") {
			p = strings.TrimSpace(p)
			if p == "" || p == `"$user"` || strings.EqualFold(p, "pg_temp") {
				continue
			}
			schema = normIdent(p)
			break
		}
	}
	return schema
}

func quoted(s string) string { return `"` + strings.ReplaceAll(s, `"`, `""`) + `"` }

// qualify prefixes an unqualified name with the schema, kept as written.
func qualify(name, schema string) string {
	if len(identPart.FindAllString(name, -1)) > 1 {
		return name
	}
	return quoted(schema) + "." + name
}

// normIdent applies PostgreSQL's rule: an unquoted name folds ASCII
// letters to lower case, a quoted one keeps its case.
func normIdent(p string) string {
	if strings.HasPrefix(p, `"`) {
		return strings.ReplaceAll(p[1:len(p)-1], `""`, `"`)
	}
	return strings.Map(func(r rune) rune {
		if r >= 'A' && r <= 'Z' {
			return r + 'a' - 'A'
		}
		return r
	}, p)
}

func identRune(r rune) bool {
	return r == '_' || r == '$' || r >= 0x80 || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')
}

// dollarTag returns the opening $tag$ at the start of rs, or "".
func dollarTag(rs []rune) string {
	for j := 1; j < len(rs); j++ {
		if rs[j] == '$' {
			if j > 1 && rs[1] >= '0' && rs[1] <= '9' {
				return "" // $1 is a parameter
			}
			return string(rs[:j+1])
		}
		if !identRune(rs[j]) {
			return ""
		}
	}
	return ""
}

func hasPrefix(rs, p []rune) bool {
	if len(rs) < len(p) {
		return false
	}
	for i := range p {
		if rs[i] != p[i] {
			return false
		}
	}
	return true
}

// StripComments removes -- and /* */ comments (nested, as PostgreSQL
// allows) that are outside quoted identifiers, string literals and
// dollar-quoted strings.
func StripComments(sql string) string { return strip(sql, false) }

// topLevel strips comments and also blanks string literals and
// dollar-quoted bodies, leaving only the statements a migration runs.
func topLevel(sql string) string { return strip(sql, true) }

func strip(sql string, blank bool) string {
	var b strings.Builder
	rs := []rune(sql)
	for i := 0; i < len(rs); i++ {
		switch {
		case rs[i] == '\'' || rs[i] == '"':
			q := rs[i]
			drop := blank && q == '\''
			b.WriteRune(q)
			for i++; i < len(rs); i++ {
				if rs[i] == q {
					if i+1 < len(rs) && rs[i+1] == q { // doubled quote
						i++
						if !drop {
							b.WriteRune(q)
							b.WriteRune(q)
						}
						continue
					}
					b.WriteRune(q)
					break
				}
				if !drop {
					b.WriteRune(rs[i])
				}
			}
		case rs[i] == '$' && (i == 0 || !identRune(rs[i-1])) && dollarTag(rs[i:]) != "":
			// A dollar-quoted string: copied through to its closing tag.
			tag := []rune(dollarTag(rs[i:]))
			b.WriteString(string(tag))
			i += len(tag)
			for ; i < len(rs); i++ {
				if rs[i] == '$' && hasPrefix(rs[i:], tag) {
					b.WriteString(string(tag))
					i += len(tag) - 1
					break
				}
				if !blank {
					b.WriteRune(rs[i])
				}
			}
		case rs[i] == '-' && i+1 < len(rs) && rs[i+1] == '-':
			for i < len(rs) && rs[i] != '\n' {
				i++
			}
			if i < len(rs) {
				b.WriteRune('\n')
			}
		case rs[i] == '/' && i+1 < len(rs) && rs[i+1] == '*':
			depth := 0
			for ; i < len(rs); i++ {
				if rs[i] == '/' && i+1 < len(rs) && rs[i+1] == '*' {
					depth++
					i++
				} else if rs[i] == '*' && i+1 < len(rs) && rs[i+1] == '/' {
					depth--
					i++
					if depth == 0 {
						break
					}
				}
			}
			b.WriteRune(' ')
		default:
			b.WriteRune(rs[i])
		}
	}
	return b.String()
}

// Streams returns stream name -> the first rule file naming it.
func Streams(root string) (map[string]string, error) {
	out := map[string]string{}
	for _, f := range AlertRuleSources {
		b, err := os.ReadFile(filepath.Join(root, f))
		if err != nil {
			return nil, err
		}
		for _, m := range streamName.FindAllStringSubmatch(string(b), -1) {
			if _, ok := out[m[1]]; !ok {
				out[m[1]] = f
			}
		}
	}
	return out, nil
}

// Policy is a retention or compression policy declared in SQL.
type Policy struct {
	Table    string // schema.name
	Kind     string // retention or compression
	Interval string
	File     string
}

var policyStart = regexp.MustCompile(`(?i)\b(add|remove)_(retention|compression)_policy\s*\(`)

var literal = regexp.MustCompile(`(?is)^(?:interval\s*)?'((?:[^']|'')*)'(?:\s*::\s*[a-z]+)?$`)

type policyCallT struct {
	remove          bool
	kind            string
	table, interval string // "" when not a literal
}

// policyCalls reads each add_/remove_ policy call's arguments, positional
// or named (relation =>, drop_after =>, compress_after =>,
// compress_created_before =>), keeping only literal values.
func policyCalls(sql string) []policyCallT {
	var out []policyCallT
	for _, ix := range policyStart.FindAllStringSubmatchIndex(sql, -1) {
		c := policyCallT{remove: strings.EqualFold(sql[ix[2]:ix[3]], "remove"), kind: strings.ToLower(sql[ix[4]:ix[5]])}
		args := splitArgs(sql[ix[1]:])
		pos := 0
		for _, a := range args {
			name, val := "", strings.TrimSpace(a)
			if i := strings.Index(val, "=>"); i > 0 {
				name, val = strings.ToLower(strings.TrimSpace(val[:i])), strings.TrimSpace(val[i+2:])
			}
			lit := ""
			if m := literal.FindStringSubmatch(val); m != nil {
				lit = strings.ReplaceAll(m[1], "''", "'")
			}
			switch {
			case name == "relation" || name == "hypertable" || (name == "" && pos == 0):
				if lit != "" {
					t := strings.ToLower(lit)
					if !strings.Contains(t, ".") {
						t = "public." + t
					}
					c.table = t
				}
			case name == "drop_after" || name == "compress_after" || name == "compress_created_before" || (name == "" && pos == 1):
				c.interval = lit
			}
			if name == "" {
				pos++
			}
		}
		out = append(out, c)
	}
	return out
}

// splitArgs splits the text after an opening parenthesis into its
// top-level arguments, up to the matching closing parenthesis.
func splitArgs(s string) []string {
	var out []string
	depth, start, inQ := 0, 0, false
	for i := 0; i < len(s); i++ {
		switch ch := s[i]; {
		case ch == '\'':
			inQ = !inQ
		case inQ:
		case ch == '(':
			depth++
		case ch == ',' && depth == 0:
			out = append(out, s[start:i])
			start = i + 1
		case ch == ')':
			if depth == 0 {
				return append(out, s[start:i])
			}
			depth--
		}
	}
	return out
}

// Policies returns the retention and compression policies the SQL sources
// declare with a literal table name and interval.
const clusterTemplate = "k8s/apps/schwab/timescaledb/templates/cluster.yaml"

var sqlRef = regexp.MustCompile(`(?m)^\s*-\s*name:\s*["']?([A-Za-z0-9._-]+)["']?\s*\n\s*key:\s*["']?([^"'\s]+)`)

// sqlFiles expands patterns in order and puts, right after the Cluster
// template, the template defining each SQL reference it makes (a Secret
// or ConfigMap CloudNativePG runs at bootstrap). A reference no template
// defines is an error: its SQL cannot be inventoried.
func sqlFiles(root string, patterns []string) ([]string, error) {
	var out []string
	seen := map[string]bool{}
	add := func(f string) {
		if !seen[f] {
			seen[f] = true
			out = append(out, f)
		}
	}
	refs, err := refFiles(root)
	if err != nil {
		return nil, err
	}
	for _, pat := range patterns {
		files, err := filepath.Glob(filepath.Join(root, pat))
		if err != nil {
			return nil, err
		}
		sort.Strings(files)
		for _, f := range files {
			add(f)
			if pat == clusterTemplate {
				for _, r := range refs {
					add(r)
				}
			}
		}
	}
	for _, r := range refs {
		add(r)
	}
	return out, nil
}

func refFiles(root string) ([]string, error) {
	b, err := os.ReadFile(filepath.Join(root, clusterTemplate))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	templates, err := filepath.Glob(filepath.Join(root, filepath.Dir(clusterTemplate), "*.yaml"))
	if err != nil {
		return nil, err
	}
	sort.Strings(templates)
	var out []string
	for _, m := range sqlRef.FindAllStringSubmatch(string(b), -1) {
		def := regexp.MustCompile(`(?m)^\s*name:\s*["']?` + regexp.QuoteMeta(m[1]) + `["']?\s*$`)
		found := ""
		for _, t := range templates {
			if strings.HasSuffix(t, filepath.Base(clusterTemplate)) {
				continue
			}
			if tb, err := os.ReadFile(t); err == nil && def.Match(tb) {
				found = t
				break
			}
		}
		if found == "" {
			return nil, fmt.Errorf("%s references %s (key %s), which no template defines: its SQL cannot be inventoried", clusterTemplate, m[1], m[2])
		}
		out = append(out, found)
	}
	return out, nil
}

// PolicyOrder is the order the database applies SQLSources in: the
// bootstrap roles SQL, the init SQL, the migration runner, then each
// migration by name.
var PolicyOrder = []string{SQLSources[4], SQLSources[3], SQLSources[1], SQLSources[2], SQLSources[0]}

// Policies replays add_ and remove_ policy calls in deployment order; the
// last word on a table and kind stands. A call whose arguments are not
// literals is not seen.
func Policies(root string) ([]Policy, error) {
	cur := map[string]Policy{}
	files, err := sqlFiles(root, PolicyOrder)
	if err != nil {
		return nil, err
	}
	{
		for _, f := range files {
			b, err := os.ReadFile(f)
			if err != nil {
				return nil, err
			}
			rel, _ := filepath.Rel(root, f)
			sql := StripComments(string(b))
			for _, call := range policyCalls(sql) {
				k := call.table + "|" + call.kind
				if call.table == "" {
					// The table is not a literal (a wrapper's parameter, say):
					// shown as unresolved so the report changes with it.
					k = "(not a literal in " + rel + ")|" + call.kind
					call.table = "(table not a literal in " + rel + ")"
				}
				if call.remove {
					delete(cur, k)
					continue
				}
				iv := call.interval
				if iv == "" {
					iv = "unresolved"
				}
				cur[k] = Policy{Table: call.table, Kind: call.kind, Interval: iv, File: rel}
			}
		}
	}
	out := make([]Policy, 0, len(cur))
	for _, p := range cur {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Table != out[j].Table {
			return out[i].Table < out[j].Table
		}
		return out[i].Kind > out[j].Kind
	})
	return out, nil
}
