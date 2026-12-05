// panels.go — row 100 (streams) is panels 101-104, row 200 (consumers)
// 201-209, row 300 (service connections) 301-307.
//
// Every server reports every stream and consumer it holds a replica of,
// so each query keeps only the leader's series. `max by` the stream and
// consumer names keeps one line across a leader change.
package natsjetstream

import (
	"strings"

	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/prometheus"
	"github.com/grafana/grafana-foundation-sdk/go/stat"
	"github.com/grafana/grafana-foundation-sdk/go/statetimeline"
	"github.com/grafana/grafana-foundation-sdk/go/timeseries"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/datasources"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/thresholds"
)

const (
	streamLeader   = `{is_stream_leader="true"}`
	consumerLeader = `{is_consumer_leader="true"}`

	byStream   = `max by (stream_name) `
	byConsumer = `max by (stream_name, consumer_name) `

	consumerLegend = "{{stream_name}}/{{consumer_name}}"

	// A table legend takes about a third of its panel. These heights show
	// every stream (3) and every durable (5) without scrolling.
	streamRowH  = 10
	durableRowH = 13
)

// advance10m is the alerts' "did this sequence move" operand: max minus min
// inside each series, so a leader election (a new series, which may report a
// lower sequence) is not movement. Keep in step with alert-rules.yaml.
func advance10m(metric string) string {
	sel := metric + consumerLeader + `[10m]`
	return byConsumer + `(max_over_time(` + sel + `) - min_over_time(` + sel + `))`
}

func pp(v float64) *float64 { return &v }

func stringPtr(s string) *string { return &s }

func query(refID, expr, legend string) *prometheus.DataqueryBuilder {
	return prometheus.NewDataqueryBuilder().RefId(refID).Expr(expr).LegendFormat(legend)
}

// series is the common timeseries shape. alertAt, when set, draws the
// matching alert's threshold as a dashed line.
func series(id uint32, title, description string, pos dashboard.GridPos, unit string, alertAt *float64) *timeseries.PanelBuilder {
	steps := []thresholds.Step{{Color: "transparent", Value: nil}}
	style := common.GraphThresholdsStyleModeOff
	if alertAt != nil {
		steps = append(steps, thresholds.Step{Color: "red", Value: alertAt})
		style = common.GraphThresholdsStyleModeDashed
	}
	return timeseries.NewPanelBuilder().
		Id(id).
		Title(title).
		Description(description).
		GridPos(pos).
		Datasource(datasources.Victoria()).
		Unit(unit).
		LineWidth(2).
		FillOpacity(10).
		ShowPoints(common.VisibilityModeNever).
		Thresholds(thresholds.Build(steps)).
		ThresholdsStyle(common.NewGraphThresholdsStyleConfigBuilder().Mode(style)).
		ColorScheme(dashboard.NewFieldColorBuilder().Mode(dashboard.FieldColorModeIdPaletteClassic)).
		Legend(common.NewVizLegendOptionsBuilder().
			ShowLegend(true).
			DisplayMode(common.LegendDisplayModeTable).
			Placement(common.LegendPlacementBottom).
			Calcs([]string{"lastNotNull", "max"})).
		Tooltip(common.NewVizTooltipOptionsBuilder().
			Mode(common.TooltipDisplayModeMulti))
}

// ---- Streams ----

func streamMessages(y int) *timeseries.PanelBuilder {
	return series(101, "Stream messages",
		"Messages held per stream, from the stream leader. SCHWAB_TOKENS is a work queue, so it is normally near zero.",
		layout.Pos(0, y, 6, streamRowH), "short", nil).
		Min(0).
		WithTarget(query("A", byStream+`(nats_stream_total_messages`+streamLeader+`)`, "{{stream_name}}"))
}

func streamBytes(y int) *timeseries.PanelBuilder {
	return series(102, "Stream bytes",
		"Bytes held per stream, and the byte limit of each stream that has one.",
		layout.Pos(6, y, 6, streamRowH), "bytes", nil).
		Min(0).
		WithTarget(query("A", byStream+`(nats_stream_total_bytes`+streamLeader+`)`, "{{stream_name}}")).
		WithTarget(query("B", byStream+`(nats_stream_limit_bytes`+streamLeader+` > 0)`, "{{stream_name}} limit"))
}

func streamByteLimit(y int) *timeseries.PanelBuilder {
	return series(103, "Bytes against the limit",
		"Sampled bytes after the limit was enforced. A publish larger than the headroom evicts (discard old) or is rejected, so this can sit below 100% while messages go before their max age. A stream with no byte limit is not drawn.",
		layout.Pos(12, y, 6, streamRowH), "percentunit", nil).
		Min(0).
		Max(1).
		WithTarget(query("A",
			byStream+`(nats_stream_total_bytes`+streamLeader+`) / `+byStream+`(nats_stream_limit_bytes`+streamLeader+` > 0)`,
			"{{stream_name}}"))
}

func streamSeqRate(y int) *timeseries.PanelBuilder {
	return series(104, "Last sequence rate (msg/s)",
		"How fast each stream's last sequence advances: the publish rate into the stream. For 5m after leadership returns to an earlier leader it can include older traffic. The exporter has no per-subject rate; Schwab Market Feed shows publishes by type.",
		layout.Pos(18, y, 6, streamRowH), "short", nil).
		Min(0).
		WithTarget(query("A",
			byStream+`(rate(nats_stream_last_seq`+streamLeader+`[5m]) and nats_stream_last_seq`+streamLeader+`)`,
			"{{stream_name}}"))
}

// ---- Consumers ----

// waitingPulls — id 201. The first term of NatsConsumerNotPulling, and
// the series its absent_over_time clauses watch: a line that stops is a
// durable no leader reports.
func waitingPulls(y int) *timeseries.PanelBuilder {
	return series(201, "Waiting pulls",
		"Pull requests waiting on the consumer leader: now, and the 10m maximum the alert reads. NatsConsumerNotPulling fires when the 10m maximum is 0 AND panel 202 is 0 for the same consumer, or when panel 208 names a durable; either must hold for a further 5m.",
		layout.Pos(0, y, 12, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_waiting`+consumerLeader+`)`, consumerLegend)).
		WithTarget(query("B", byConsumer+`(max_over_time(nats_consumer_num_waiting`+consumerLeader+`[10m]))`, consumerLegend+" max 10m"))
}

func deliveredAdvance(y int) *timeseries.PanelBuilder {
	return series(202, "NotPulling term: delivered advance (10m)",
		"How far the delivered consumer sequence moved in 10 minutes: the second term of NatsConsumerNotPulling. A busy consumer may have no waiting pull, but it moves here. 0 on its own is a quiet consumer. Measured inside each series, so a change of consumer, stream or meta leader is not movement; nor is a delivery that falls only between the old leader's last sample and the new one's first. If leadership returns within 10m to an earlier combination of leaders that now reports another sequence, the difference shows here.",
		layout.Pos(12, y, 12, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A", advance10m("nats_consumer_delivered_consumer_seq"), consumerLegend))
}

func pending(y int) *timeseries.PanelBuilder {
	return series(203, "Pending",
		"Messages in the stream not yet delivered to the consumer. NatsConsumerBacklog's pending branch is this above 1,000 AND panel 204 at 0 or more. It fires after 30m in which one consumer met this branch or the stalled-ack branch (panels 205, 206); passing from one to the other keeps the timer. In a scrape gap this graph can go blank while vmalert still reads the last sample: panel 209 says whether the alert is active.",
		layout.Pos(0, y, 12, durableRowH), "short", pp(1000)).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_pending`+consumerLeader+`)`, consumerLegend))
}

// pendingSlope — id 204. No Min: a draining backlog is negative.
func pendingSlope(y int) *timeseries.PanelBuilder {
	return series(204, "Pending slope (30m)",
		"Change in pending per second over 30 minutes. Below 0 the backlog is draining, which holds off the pending-count branch of NatsConsumerBacklog only. The stalled-acknowledgement branch (panels 205 and 206) can fire while pending drains.",
		layout.Pos(12, y, 12, durableRowH), "short", nil).
		WithTarget(query("A",
			`deriv((`+byConsumer+`(nats_consumer_num_pending`+consumerLeader+`))[30m:1m])`,
			consumerLegend))
}

func ackPending(y int) *timeseries.PanelBuilder {
	return series(205, "Ack pending",
		"Messages delivered and not yet acknowledged: now, and the 10m minimum. NatsConsumerBacklog's stalled-ack branch is the 10m minimum above 0 AND panel 206 at 0. It shares one 30m timer with the pending branch (panels 203, 204).",
		layout.Pos(0, y, 8, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_ack_pending`+consumerLeader+`)`, consumerLegend)).
		WithTarget(query("B", `min by (stream_name, consumer_name) (min_over_time(nats_consumer_num_ack_pending`+consumerLeader+`[10m]))`, consumerLegend+" min 10m"))
}

func ackFloorAdvance(y int) *timeseries.PanelBuilder {
	return series(206, "Backlog term: ack floor advance (10m)",
		"How far the ack floor (a stream sequence) moved in 10 minutes. 0 while panel 205's minimum is above 0 means a message is delivered and never completed. Measured inside each series, as on panel 202, so a leader change is not movement.",
		layout.Pos(8, y, 8, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A", advance10m("nats_consumer_ack_floor_stream_seq"), consumerLegend))
}

func deliveryRate(y int) *timeseries.PanelBuilder {
	return series(207, "Delivery rate (msg/s)",
		"Deliveries per second, redeliveries included. Rated inside each leader's own series, so a handoff between two leaders at different sequences is not counted. If leadership returns to an earlier leader within 5m, its older samples can show traffic that has stopped.",
		layout.Pos(16, y, 8, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A",
			byConsumer+`(rate(nats_consumer_delivered_consumer_seq`+consumerLeader+`[5m]) and nats_consumer_delivered_consumer_seq`+consumerLeader+`)`,
			consumerLegend))
}

// monitoredDurables are the durables NatsConsumerNotPulling watches for
// absence. Keep in step with alert-rules.yaml.
var monitoredDurables = []struct{ stream, name string }{
	{"SCHWAB_TOKENS", "go-notify"},
	{"SCHWAB_MARKET", "market-store"},
	{"SCHWAB_MARKET", "market-store-account"},
	{"SCHWAB_MARKET", "market-store-options"},
	{"EVENTS", "market-store-events"},
}

// missingDurables — id 208. The alert's absent_over_time clauses: a
// durable gone for the whole range draws nothing on panel 201.
func missingDurables(y int) *stat.PanelBuilder {
	clauses := make([]string, 0, len(monitoredDurables))
	for _, d := range monitoredDurables {
		clauses = append(clauses, `absent_over_time(nats_consumer_num_waiting{stream_name="`+d.stream+`",consumer_name="`+d.name+`",is_consumer_leader="true"}[10m])`)
	}
	return stat.NewPanelBuilder().
		Id(208).
		Title("Durables no leader reports (10m)").
		Description("The absent_over_time clauses of NatsConsumerNotPulling, at the end of the selected range. A named durable was deleted and not recreated, has no leader, or the exporter stopped.").
		GridPos(layout.Pos(0, y, 6, 6)).
		Datasource(datasources.Victoria()).
		WithTarget(query("A", strings.Join(clauses, " or "), "{{consumer_name}}").Instant()).
		NoValue("all reported").
		Mappings([]dashboard.ValueMapping{valueMapping("1", "missing", "red")}).
		Thresholds(thresholds.Build([]thresholds.Step{
			{Color: "green", Value: nil},
			{Color: "red", Value: pp(1)},
		})).
		ColorMode(common.BigValueColorModeBackground).
		GraphMode(common.BigValueGraphModeNone).
		TextMode(common.BigValueTextModeValueAndName).
		ReduceOptions(common.NewReduceDataOptionsBuilder().
			Calcs([]string{"lastNotNull"}))
}

// alertState — id 209. vmalert's own record of the three rules.
func alertState(y int) *statetimeline.PanelBuilder {
	return statetimeline.NewPanelBuilder().
		Id(209).
		Title("Nats* alerts: pending and firing").
		Description("vmalert's ALERTS series for NatsConsumeFailing, NatsConsumerNotPulling and NatsConsumerBacklog, one lane per alert instance; a NatsConsumerNotPulling lane marked missing comes from a missing-durable clause. Each point covers the step ending there, so a lane starts and ends up to one step after the alert did; zoom in for exact times.").
		GridPos(layout.Pos(6, y, 18, 6)).
		Interval("1m"). // at least vmalert's 20s evaluation, or zooming in draws gaps
		Datasource(datasources.Victoria()).
		WithTarget(query("A",
			`max by (alertname, alertstate, namespace, pod, stream_name, consumer_name, consumer, kind) (label_replace(max_over_time(ALERTS{alertname=~"NatsConsume.*"}[$__interval]), "kind", "missing", "is_consumer_leader", "true"))`,
			"{{alertname}} {{alertstate}} {{stream_name}} {{consumer_name}}{{consumer}} {{kind}} {{pod}}")).
		Mappings([]dashboard.ValueMapping{valueMapping("1", "active", "red")}).
		Thresholds(thresholds.Build([]thresholds.Step{
			{Color: "transparent", Value: nil},
		})).
		ShowValue(common.VisibilityModeNever).
		MergeValues(true).
		RowHeight(0.8)
}

func valueMapping(value, text, color string) dashboard.ValueMapping {
	vm := dashboard.ValueMap{
		Type: dashboard.MappingTypeValueToText,
		Options: map[string]dashboard.ValueMappingResult{
			value: {Text: stringPtr(text), Color: stringPtr(color)},
		},
	}
	return dashboard.ValueMapping{ValueMap: &vm}
}

// ---- Service connections ----

func consumeErrors(y int) *timeseries.PanelBuilder {
	return series(301, "Consume errors (15m)",
		"The expression of NatsConsumeFailing, which fires above 15. Then check the pod's logs for 'consume failing' and 'consume did not recover'.",
		layout.Pos(0, y, 12, 8), "short", pp(15)).
		Min(0).
		WithTarget(query("A",
			`sum by (namespace, pod, consumer) (increase(natsconn_consume_errors_total[15m]))`,
			"{{consumer}} ({{pod}})"))
}

func consumeErrorsByClass(y int) *timeseries.PanelBuilder {
	return series(302, "Consume errors by class (15m)",
		"The same errors split by class.",
		layout.Pos(12, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A",
			`sum by (namespace, pod, consumer, class) (increase(natsconn_consume_errors_total[15m]))`,
			"{{consumer}} {{class}} ({{pod}})"))
}

func redeliveries(y int) *timeseries.PanelBuilder {
	return series(303, "Redelivered messages",
		"Messages the consumer has delivered more than once and not yet had acknowledged.",
		layout.Pos(0, y, 12, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_redelivered`+consumerLeader+`)`, consumerLegend))
}

func recreations(y int) *timeseries.PanelBuilder {
	return series(304, "Consume iterator recoveries (15m)",
		"Times a consume runner recovered from a terminal error by reapplying the consumer config and opening a new iterator. The durable and its ack state may have survived.",
		layout.Pos(12, y, 12, durableRowH), "short", nil).
		Min(0).
		WithTarget(query("A",
			`sum by (consumer) (increase(natsconn_consumer_recreations_total[15m]))`,
			"{{consumer}}"))
}

func connected(y int) *statetimeline.PanelBuilder {
	return statetimeline.NewPanelBuilder().
		Id(305).
		Title("Connected").
		Description("Each service pod's NATS connections; red means a disconnect was scraped in the step ending there. A gap means the pod reported nothing.").
		GridPos(layout.Pos(0, y, 24, 14)).
		Datasource(datasources.Victoria()).
		Interval("1m").
		WithTarget(query("A", `min by (namespace, pod, conn) (min_over_time(natsconn_connected[$__interval]))`, "{{conn}} ({{pod}})")).
		Mappings([]dashboard.ValueMapping{
			valueMapping("0", "Disconnected", "red"),
			valueMapping("1", "Connected", "green"),
		}).
		Thresholds(thresholds.Build([]thresholds.Step{
			{Color: "transparent", Value: nil},
		})).
		ShowValue(common.VisibilityModeNever).
		MergeValues(true).
		RowHeight(0.8)
}

func disconnects(y int) *timeseries.PanelBuilder {
	return series(306, "Disconnects (15m)",
		"Lost connections per client; each counts one consume error at most. NatsConsumerNotPulling needs a durable with no waiting pull and no delivery for 10m, or a named durable no leader reports for 10m (panel 208), either held 5m more. It does not watch publishers: use panel 305.",
		layout.Pos(0, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A", `sum by (conn) (increase(natsconn_disconnects_total[15m]))`, "{{conn}}"))
}

func asyncErrors(y int) *timeseries.PanelBuilder {
	return series(307, "Async errors (15m)",
		"Errors the NATS client reported asynchronously, such as a slow subscriber.",
		layout.Pos(12, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A", `sum by (conn) (increase(natsconn_async_errors_total[15m]))`, "{{conn}}"))
}
