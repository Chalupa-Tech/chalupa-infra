package main

import (
	"reflect"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/measure"
)

func TestVanished(t *testing.T) {
	old := &measure.Measured{Streams: []measure.Stream{{Name: "A"}, {Name: "B"}},
		Relations: []measure.Relation{{Name: "public.x"}, {Name: "public.y"}}}
	cur := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}}}
	if got, want := vanished(old, cur, nil), []string{"stream B", "relation public.y"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	if got := vanished(old, cur, []string{"B", "public.y"}); len(got) != 0 {
		t.Fatalf("retired names still reported: %v", got)
	}
}
