"""Measure only the ephemeral local inference child, never other processes."""
from __future__ import annotations

import os
from pathlib import Path
import platform


def _windows(pid):
    import ctypes as c
    from ctypes import wintypes as w

    class Memory(c.Structure):
        _fields_ = [("cb", w.DWORD), ("faults", w.DWORD),
                    ("peak_working_set", c.c_size_t), ("working_set", c.c_size_t),
                    ("other", c.c_size_t * 6)]

    kernel = c.WinDLL("kernel32", use_last_error=True)
    ps = c.WinDLL("psapi", use_last_error=True)
    kernel.OpenProcess.argtypes = [w.DWORD, w.BOOL, w.DWORD]
    kernel.OpenProcess.restype = w.HANDLE
    kernel.CloseHandle.argtypes = [w.HANDLE]
    kernel.GetProcessTimes.argtypes = [w.HANDLE] + [c.POINTER(w.FILETIME)]*4
    ps.GetProcessMemoryInfo.argtypes = [w.HANDLE, c.POINTER(Memory), w.DWORD]
    handle = kernel.OpenProcess(0x0400 | 0x0010, False, pid)  # query & memory accounting
    if not handle:
        raise c.WinError(c.get_last_error())
    try:
        times = [w.FILETIME() for _ in range(4)]
        mem = Memory()
        mem.cb = c.sizeof(mem)
        if not kernel.GetProcessTimes(handle, *(c.byref(t) for t in times)):
            raise c.WinError(c.get_last_error())
        if not ps.GetProcessMemoryInfo(handle, c.byref(mem), mem.cb):
            raise c.WinError(c.get_last_error())
        used = sum((t.dwHighDateTime << 32) + t.dwLowDateTime for t in times[2:])
        return {"cpu_seconds": round(used / 10_000_000, 4), "peak_resident_bytes": mem.peak_working_set,
                "memory_metric": "PeakWorkingSetSize"}
    finally:
        kernel.CloseHandle(handle)


def _linux(pid):
    base = Path("/proc") / str(pid)
    fields = (base / "stat").read_text().rsplit(")", 1)[1].split()
    ticks = int(fields[11]) + int(fields[12])
    lines = (base / "status").read_text().splitlines()
    peak = next(int(s.split()[1]) * 1024 for s in lines if s.startswith("VmHWM:"))
    return {"cpu_seconds": round(ticks / os.sysconf("SC_CLK_TCK"), 4),
            "peak_resident_bytes": peak, "memory_metric": "VmHWM"}


def child_usage(child):
    read = {"Windows": _windows, "Linux": _linux}.get(platform.system())
    if read and child.poll() is None:
        try:
            return read(child.pid)
        except (OSError, ValueError, IndexError, StopIteration, AttributeError):
            pass
    return {"cpu_seconds": None, "peak_resident_bytes": None, "memory_metric": None}
