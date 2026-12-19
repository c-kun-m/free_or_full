// Package benchclock provides a monotonic microsecond counter for benchmarks.
package benchclock

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

// Windows time.Since may round a short SQLite query down to zero. Use a
// separate local tick per call so concurrent samples never share a buffer.
func New() func() float64 {
	kernel := windows.NewLazySystemDLL("kernel32.dll")
	counter := kernel.NewProc("QueryPerformanceCounter")
	var frequency int64
	ok, _, _ := kernel.NewProc("QueryPerformanceFrequency").Call(uintptr(unsafe.Pointer(&frequency)))
	if ok == 0 || frequency <= 0 {
		panic("high resolution performance counter unavailable")
	}
	return func() float64 {
		var tick int64
		ok, _, _ := counter.Call(uintptr(unsafe.Pointer(&tick)))
		if ok == 0 {
			panic("failed to read performance counter")
		}
		return float64(tick) * 1e6 / float64(frequency)
	}
}
