package memory

import (
	"syscall"
	"unsafe"
)

// On Windows time.Since can report 0 for a sub-millisecond SQLite query.
// Use the system's high resolution counter only in benchmark builds.
func init() {
	benchmarkClock = func() func() float64 {
		kernel := syscall.NewLazyDLL("kernel32.dll")
		counter := kernel.NewProc("QueryPerformanceCounter")
		var frequency, tick int64
		kernel.NewProc("QueryPerformanceFrequency").Call(uintptr(unsafe.Pointer(&frequency)))
		counter.Call(uintptr(unsafe.Pointer(&tick)))
		return func() float64 {
			counter.Call(uintptr(unsafe.Pointer(&tick)))
			return float64(tick) * 1e6 / float64(frequency)
		}
	}
}
