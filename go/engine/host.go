package engine

import "sync"

// hostLabel names the app a running session lives in ("Rex", "GoLand", "Ghostty", "Zed"), or "" when it
// cannot be told (tmux, ssh). Finding it runs ps, so each pid is looked up once and remembered.

var (
	hostMu      sync.Mutex
	hostCache   = map[int]string{}
	hostPending = map[int]bool{}
)

// lookupHost finds the host of pid without caching.
func lookupHost(pid int) string {
	if _, name := hostOf(pid); name != "" {
		if isRexHost(name) {
			return "Rex"
		}
		return name
	}
	return jetbrainsHost(pid)
}

// hostLabel returns the host of pid, running ps on the first call for that pid.
func hostLabel(pid int) string {
	hostMu.Lock()
	if h, ok := hostCache[pid]; ok {
		hostMu.Unlock()
		return h
	}
	hostMu.Unlock()
	h := lookupHost(pid)
	hostMu.Lock()
	hostCache[pid] = h
	hostMu.Unlock()
	return h
}

// cachedHost returns the remembered host of pid without running anything. For a pid not seen yet it starts
// a lookup in the background, so the next call has the answer. It is for the exec-free refresh tick.
func cachedHost(pid int) string {
	hostMu.Lock()
	defer hostMu.Unlock()
	if h, ok := hostCache[pid]; ok {
		return h
	}
	if !hostPending[pid] {
		hostPending[pid] = true
		go func() {
			h := lookupHost(pid)
			hostMu.Lock()
			hostCache[pid] = h
			delete(hostPending, pid)
			hostMu.Unlock()
		}()
	}
	return ""
}
