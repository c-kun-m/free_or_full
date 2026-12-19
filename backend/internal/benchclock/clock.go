//go:build !windows

// Package benchclock provides a monotonic microsecond counter for benchmarks.
package benchclock

import "time"

func New() func() float64 {
	start := time.Now()
	return func() float64 { return float64(time.Since(start).Nanoseconds()) / 1e3 }
}
