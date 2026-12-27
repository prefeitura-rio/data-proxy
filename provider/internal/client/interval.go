package client

import (
	"errors"
	"fmt"
	"math/big"
	"regexp"
	"strings"
	"time"
)

// Interval preserves numeric precision and explicit temporal bounds as strings.
type Interval struct {
	Type   string  `json:"type"`
	Lower  *string `json:"lower,omitempty"`
	Upper  *string `json:"upper,omitempty"`
	Bounds string  `json:"bounds"`
}

// ErrInvalidInterval identifies a malformed or empty range grant.
var (
	ErrInvalidInterval  = errors.New("invalid interval")
	numericEndpoint     = regexp.MustCompile(`^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d{1,2})?$`)
	fractionalTimestamp = regexp.MustCompile(`\.([0-9]+)`)
)

// Normalized supplies the same inclusive default as the database.
func (r Interval) Normalized() Interval {
	if r.Bounds == "" {
		r.Bounds = "[]"
	}
	return r
}

// Validate rejects ambiguous dates, non-finite numbers, reversed bounds and empty intervals.
func (r Interval) Validate() error {
	r = r.Normalized()
	if r.Lower == nil && r.Upper == nil {
		return fmt.Errorf("%w: at least one endpoint is required", ErrInvalidInterval)
	}
	if r.Bounds != "[]" && r.Bounds != "[)" && r.Bounds != "(]" && r.Bounds != "()" {
		return fmt.Errorf("%w: unknown bounds", ErrInvalidInterval)
	}
	comparison := -1
	if r.Type == "number" {
		var values [2]*big.Rat
		for i, endpoint := range []*string{r.Lower, r.Upper} {
			if endpoint == nil {
				continue
			}
			if len(*endpoint) > 128 || !numericEndpoint.MatchString(*endpoint) {
				return fmt.Errorf("%w: use finite decimal numbers", ErrInvalidInterval)
			}
			value, ok := new(big.Rat).SetString(*endpoint)
			if !ok {
				return fmt.Errorf("%w: invalid number", ErrInvalidInterval)
			}
			decimal := strings.TrimSuffix(strings.TrimRight(value.FloatString(38), "0"), ".")
			roundTrip, ok := new(big.Rat).SetString(decimal)
			parts := strings.SplitN(decimal, ".", 2)
			width := len(strings.TrimLeft(strings.TrimPrefix(parts[0], "-"), "0"))
			if len(parts) == 2 {
				width += len(parts[1])
			}
			if !ok || roundTrip.Cmp(value) != 0 || width > 38 {
				return fmt.Errorf("%w: numeric precision exceeds 38 digits", ErrInvalidInterval)
			}
			values[i] = value
		}
		if values[0] != nil && values[1] != nil {
			comparison = values[0].Cmp(values[1])
		}
	} else {
		layout := time.DateOnly
		switch r.Type {
		case "date":
		case "timestamp":
			layout = "2006-01-02T15:04:05.999999"
		case "timestamptz":
			layout = time.RFC3339Nano
		default:
			return fmt.Errorf("%w: unsupported type", ErrInvalidInterval)
		}
		var values [2]time.Time
		for i, endpoint := range []*string{r.Lower, r.Upper} {
			if endpoint == nil {
				continue
			}
			fraction := fractionalTimestamp.FindStringSubmatch(*endpoint)
			if len(fraction) > 1 && len(fraction[1]) > 6 {
				return fmt.Errorf("%w: at most six fractional timestamp digits", ErrInvalidInterval)
			}
			value, err := time.Parse(layout, strings.Replace(*endpoint, " ", "T", 1))
			if err != nil {
				return fmt.Errorf("%w: use an ISO %s endpoint: %w", ErrInvalidInterval, r.Type, err)
			}
			values[i] = value
		}
		if r.Lower != nil && r.Upper != nil {
			comparison = values[0].Compare(values[1])
		}
	}
	if comparison > 0 || (comparison == 0 && r.Bounds != "[]") {
		return fmt.Errorf("%w: reversed or empty interval", ErrInvalidInterval)
	}
	return nil
}
