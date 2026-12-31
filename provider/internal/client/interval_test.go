package client_test

import (
	"data-proxy/internal/client"
	"testing"
)

func TestIntervalValidation(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, kind, lower, upper, bounds string
		valid                            bool
	}{
		{"inclusive number", "number", "1", "1000", "[]", true},
		{"exclusive upper", "number", "1", "1000", "[)", true},
		{"large integers", "number", "9007199254740993", "9007199254740994", "[]", true},
		{"reversed", "number", "10", "1", "[]", false},
		{"empty", "number", "1", "1", "()", false},
		{"nan", "number", "NaN", "1", "[]", false},
		{"date", "date", "2026-01-01", "2026-01-31", "[]", true},
		{"ambiguous date", "date", "01/02/2026", "", "[]", false},
		{"timezone required", "timestamptz", "2026-01-01T00:00:00", "", "[]", false},
		{"timezone", "timestamptz", "2026-01-01T00:00:00Z", "", "[]", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var lower, upper *string
			if tc.lower != "" {
				lower = &tc.lower
			}
			if tc.upper != "" {
				upper = &tc.upper
			}
			r := client.Interval{Type: tc.kind, Lower: lower, Upper: upper, Bounds: tc.bounds}
			if err := r.Validate(); (err == nil) != tc.valid {
				t.Fatalf("Validate() = %v, want valid=%t", err, tc.valid)
			}
		})
	}
}
