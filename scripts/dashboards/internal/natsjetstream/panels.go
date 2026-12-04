// panels.go — row 100 (streams) is panels 101-104, row 200 (consumers)
// 201-207, row 300 (service connections) 301-307.
//
// Every server reports every stream and consumer it holds a replica of,
// so each query keeps only the leader's series. `max by` the stream and
// consumer names keeps one line across a leader change.
package natsjetstream

import (
	"github.com/grafana/grafana-foundation-sdk/go/common"
	"github.com/grafana/grafana-foundation-sdk/go/dashboard"
	"github.com/grafana/grafana-foundation-sdk/go/prometheus"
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
)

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
		layout.Pos(0, y, 6, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byStream+`(nats_stream_total_messages`+streamLeader+`)`, "{{stream_name}}"))
}

func streamBytes(y int) *timeseries.PanelBuilder {
	return series(102, "Stream bytes",
		"Bytes held per stream, and the byte limit of each stream that has one.",
		layout.Pos(6, y, 6, 8), "bytes", nil).
		Min(0).
		WithTarget(query("A", byStream+`(nats_stream_total_bytes`+streamLeader+`)`, "{{stream_name}}")).
		WithTarget(query("B", byStream+`(nats_stream_limit_bytes`+streamLeader+` > 0)`, "{{stream_name}} limit"))
}

func streamByteLimit(y int) *timeseries.PanelBuilder {
	return series(103, "Bytes against the limit",
		"Share of the byte limit in use. At 100% the stream's discard policy applies; with discard old, messages go before their max age. A stream with no byte limit is not drawn.",
		layout.Pos(12, y, 6, 8), "percentunit", nil).
		Min(0).
		Max(1).
		WithTarget(query("A",
			byStream+`(nats_stream_total_bytes`+streamLeader+`) / `+byStream+`(nats_stream_limit_bytes`+streamLeader+` > 0)`,
			"{{stream_name}}"))
}

func streamSeqRate(y int) *timeseries.PanelBuilder {
	return series(104, "Last sequence rate (msg/s)",
		"How fast each stream's last sequence advances: the publish rate into the stream. The exporter has no per-subject rate; Schwab Market Feed shows publishes by type.",
		layout.Pos(18, y, 6, 8), "short", nil).
		Min(0).
		WithTarget(query("A",
			`rate((`+byStream+`(nats_stream_last_seq`+streamLeader+`))[5m:30s])`,
			"{{stream_name}}"))
}

// ---- Consumers ----

// waitingPulls — id 201. The first term of NatsConsumerNotPulling, and
// the series its absent_over_time clauses watch: a line that stops is a
// durable no leader reports.
func waitingPulls(y int) *timeseries.PanelBuilder {
	return series(201, "Waiting pulls",
		"Pull requests waiting on the consumer leader: now, and the 10m maximum the alert reads. NatsConsumerNotPulling fires (for 5m) when the 10m maximum is 0 AND panel 202 is 0 for the same consumer, or when go-notify, market-store, market-store-options or market-store-events has had no series here for 10m.",
		layout.Pos(0, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_waiting`+consumerLeader+`)`, consumerLegend)).
		WithTarget(query("B", byConsumer+`(max_over_time(nats_consumer_num_waiting`+consumerLeader+`[10m]))`, consumerLegend+" max 10m"))
}

func deliveredChanges(y int) *timeseries.PanelBuilder {
	return series(202, "Delivered sequence changes (10m)",
		"How often the delivered consumer sequence moved in 10 minutes: the second term of NatsConsumerNotPulling. A busy consumer may have no waiting pull, but it moves here. 0 on its own is a quiet consumer.",
		layout.Pos(12, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(changes(nats_consumer_delivered_consumer_seq`+consumerLeader+`[10m]))`, consumerLegend))
}

func pending(y int) *timeseries.PanelBuilder {
	return series(203, "Pending",
		"Messages in the stream not yet delivered to the consumer. NatsConsumerBacklog fires when this is above 1,000 AND panel 204 is 0 or more, for 30m.",
		layout.Pos(0, y, 12, 8), "short", pp(1000)).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_pending`+consumerLeader+`)`, consumerLegend))
}

// pendingSlope — id 204. No Min: a draining backlog is negative.
func pendingSlope(y int) *timeseries.PanelBuilder {
	return series(204, "Pending slope (30m)",
		"Change in pending per second over 30 minutes. Below 0 the backlog is draining, which holds NatsConsumerBacklog off.",
		layout.Pos(12, y, 12, 8), "short", nil).
		WithTarget(query("A",
			`deriv((`+byConsumer+`(nats_consumer_num_pending`+consumerLeader+`))[30m:1m])`,
			consumerLegend))
}

func ackPending(y int) *timeseries.PanelBuilder {
	return series(205, "Ack pending",
		"Messages delivered and not yet acknowledged: now, and the 10m minimum. NatsConsumerBacklog also fires when the 10m minimum is above 0 AND panel 206 is 0, for 30m.",
		layout.Pos(0, y, 8, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_ack_pending`+consumerLeader+`)`, consumerLegend)).
		WithTarget(query("B", `min by (stream_name, consumer_name) (min_over_time(nats_consumer_num_ack_pending`+consumerLeader+`[10m]))`, consumerLegend+" min 10m"))
}

func ackFloorChanges(y int) *timeseries.PanelBuilder {
	return series(206, "Ack floor changes (10m)",
		"How often the ack floor moved in 10 minutes. 0 while panel 205's minimum is above 0 means a message is delivered and never completed.",
		layout.Pos(8, y, 8, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(changes(nats_consumer_ack_floor_stream_seq`+consumerLeader+`[10m]))`, consumerLegend))
}

func deliveryRate(y int) *timeseries.PanelBuilder {
	return series(207, "Delivery rate (msg/s)",
		"Deliveries per second, redeliveries included.",
		layout.Pos(16, y, 8, 8), "short", nil).
		Min(0).
		WithTarget(query("A",
			`rate((`+byConsumer+`(nats_consumer_delivered_consumer_seq`+consumerLeader+`))[5m:30s])`,
			consumerLegend))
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
			`sum by (consumer, class) (increase(natsconn_consume_errors_total[15m]))`,
			"{{consumer}} {{class}}"))
}

func redeliveries(y int) *timeseries.PanelBuilder {
	return series(303, "Redelivered messages",
		"Messages the consumer has delivered more than once and not yet had acknowledged.",
		layout.Pos(0, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A", byConsumer+`(nats_consumer_num_redelivered`+consumerLeader+`)`, consumerLegend))
}

func recreations(y int) *timeseries.PanelBuilder {
	return series(304, "Consumer recreations (15m)",
		"Times a service recreated its durable.",
		layout.Pos(12, y, 12, 8), "short", nil).
		Min(0).
		WithTarget(query("A",
			`sum by (consumer) (increase(natsconn_consumer_recreations_total[15m]))`,
			"{{consumer}}"))
}

func connected(y int) *statetimeline.PanelBuilder {
	mapping := func(value, text, color string) dashboard.ValueMapping {
		vm := dashboard.ValueMap{
			Type: dashboard.MappingTypeValueToText,
			Options: map[string]dashboard.ValueMappingResult{
				value: {Text: stringPtr(text), Color: stringPtr(color)},
			},
		}
		return dashboard.ValueMapping{ValueMap: &vm}
	}
	return statetimeline.NewPanelBuilder().
		Id(305).
		Title("Connected").
		Description("Each service's NATS connections. A gap means the pod reported nothing.").
		GridPos(layout.Pos(0, y, 8, 8)).
		Datasource(datasources.Victoria()).
		WithTarget(query("A", `min by (conn) (natsconn_connected)`, "{{conn}}")).
		Mappings([]dashboard.ValueMapping{
			mapping("0", "Disconnected", "red"),
			mapping("1", "Connected", "green"),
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
		"Lost connections per client. A lost connection counts one consume error at most, so NatsConsumerNotPulling is what pages for a long outage.",
		layout.Pos(8, y, 8, 8), "short", nil).
		Min(0).
		WithTarget(query("A", `sum by (conn) (increase(natsconn_disconnects_total[15m]))`, "{{conn}}"))
}

func asyncErrors(y int) *timeseries.PanelBuilder {
	return series(307, "Async errors (15m)",
		"Errors the NATS client reported asynchronously, such as a slow subscriber.",
		layout.Pos(16, y, 8, 8), "short", nil).
		Min(0).
		WithTarget(query("A", `sum by (conn) (increase(natsconn_async_errors_total[15m]))`, "{{conn}}"))
}
