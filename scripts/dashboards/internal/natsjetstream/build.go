// Package natsjetstream composes the NATS JetStream dashboard
// (alert-triage phase-21): streams and durable consumers from the
// prometheus-nats-exporter sidecar, and the services' natsconn_* series.
// The panels the nats-consumers alerts read (alert-rules.yaml) carry the
// alert's own expressions and thresholds.
package natsjetstream

import (
	"bytes"
	"encoding/json"
	"fmt"

	"github.com/grafana/grafana-foundation-sdk/go/dashboard"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/layout"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/dashboards/internal/common/normalize"
)

const (
	dashboardTitle = "NATS JetStream"
	dashboardUID   = "nats-jetstream"

	streamRowID   = 100
	consumerRowID = 200
	clientRowID   = 300
	alertRowH     = 6
	streamRowY    = 0
	consumerRowY  = streamRowY + 1 + streamRowH
	clientRowY    = consumerRowY + 1 + 3*durableRowH + alertRowH
)

func crossDashLinks() []*dashboard.DashboardLinkBuilder {
	link := func(title, url, icon string) *dashboard.DashboardLinkBuilder {
		return dashboard.NewDashboardLinkBuilder(title).
			Type(dashboard.DashboardLinkTypeLink).
			Icon(icon).
			Url(url).
			TargetBlank(false).
			KeepTime(true)
	}
	return []*dashboard.DashboardLinkBuilder{
		link("Schwab Market Feed", "/d/schwab-feed", "dashboard"),
		link("Logs Explorer", "/d/victorialogs-explorer", "doc"),
	}
}

func compose() (dashboard.Dashboard, error) {
	db := dashboard.NewDashboardBuilder(dashboardTitle).
		Uid(dashboardUID).
		Editable().
		Tooltip(dashboard.DashboardCursorSyncCrosshair).
		Tags([]string{"chalupa", "platform", "nats"}).
		Refresh("1m").
		Time("now-24h", "now")
	for _, l := range crossDashLinks() {
		db.Link(l)
	}

	db.WithRow(layout.Row(streamRowID, streamRowY, "Streams"))
	db.WithPanel(streamMessages(streamRowY + 1))
	db.WithPanel(streamBytes(streamRowY + 1))
	db.WithPanel(streamByteLimit(streamRowY + 1))
	db.WithPanel(streamSeqRate(streamRowY + 1))

	db.WithRow(layout.Row(consumerRowID, consumerRowY, "Consumers (NatsConsumerNotPulling, NatsConsumerBacklog)"))
	db.WithPanel(waitingPulls(consumerRowY + 1))
	db.WithPanel(deliveredAdvance(consumerRowY + 1))
	db.WithPanel(pending(consumerRowY + 1 + durableRowH))
	db.WithPanel(pendingSlope(consumerRowY + 1 + durableRowH))
	db.WithPanel(ackPending(consumerRowY + 1 + 2*durableRowH))
	db.WithPanel(ackFloorAdvance(consumerRowY + 1 + 2*durableRowH))
	db.WithPanel(deliveryRate(consumerRowY + 1 + 2*durableRowH))
	db.WithPanel(missingDurables(consumerRowY + 1 + 3*durableRowH))
	db.WithPanel(alertState(consumerRowY + 1 + 3*durableRowH))

	db.WithRow(layout.Row(clientRowID, clientRowY, "Service connections (NatsConsumeFailing)"))
	db.WithPanel(consumeErrors(clientRowY + 1))
	db.WithPanel(consumeErrorsByClass(clientRowY + 1))
	db.WithPanel(redeliveries(clientRowY + 9))
	db.WithPanel(recreations(clientRowY + 9))
	db.WithPanel(connected(clientRowY + 9 + durableRowH))
	db.WithPanel(disconnects(clientRowY + 23 + durableRowH))
	db.WithPanel(asyncErrors(clientRowY + 23 + durableRowH))
	return db.Build()
}

// Render returns the canonical, committable JSON. Builds twice and fails
// if the two builds differ.
func Render() ([]byte, error) {
	first, err := encode()
	if err != nil {
		return nil, err
	}
	second, err := encode()
	if err != nil {
		return nil, err
	}
	if !bytes.Equal(first, second) {
		return nil, fmt.Errorf("non-deterministic build: two consecutive renders produced different JSON")
	}
	return first, nil
}

func encode() ([]byte, error) {
	model, err := compose()
	if err != nil {
		return nil, fmt.Errorf("compose: %w", err)
	}
	raw, err := json.Marshal(model)
	if err != nil {
		return nil, fmt.Errorf("marshal SDK output: %w", err)
	}
	return normalize.Render(raw)
}
