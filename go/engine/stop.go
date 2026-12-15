package engine

import (
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// StopResult says what StopSession did.
type StopResult struct {
	Signal  string `json:"signal"`  // TERM or KILL
	Stopped bool   `json:"stopped"` // the process was gone within a few seconds
	PID     int    `json:"pid"`
}

// isClaudeCommand reports whether a process command line is a claude CLI. Stopping is limited to those,
// because a pid file can outlive its process and the pid can be reused.
func isClaudeCommand(cmd string) bool {
	for _, f := range strings.Fields(cmd) {
		base := f[strings.LastIndex(f, "/")+1:]
		if base == "claude" {
			return true
		}
	}
	return false
}

// protectedPID reports whether pid is this process or one of its ancestors, which StopSession never signals.
func protectedPID(pid int) bool {
	for p, i := os.Getpid(), 0; p > 1 && i < 16; i++ {
		if p == pid {
			return true
		}
		out, err := exec.Command("ps", "-o", "ppid=", "-p", strconv.Itoa(p)).Output()
		if err != nil {
			return false
		}
		next, err := strconv.Atoi(strings.TrimSpace(string(out)))
		if err != nil {
			return false
		}
		p = next
	}
	return false
}

// StopSession ends a running session's claude process: SIGTERM, or SIGKILL when force is set. It only signals
// the pid recorded for the session, and only while that pid still runs a claude command. It waits a few
// seconds and reports whether the process is gone.
func (e *Engine) StopSession(li LiveInfo, force bool) (StopResult, error) {
	res := StopResult{Signal: "TERM", PID: li.PID}
	if li.PID <= 1 {
		return res, fmt.Errorf("no process for this session")
	}
	out, err := exec.Command("ps", "-p", strconv.Itoa(li.PID), "-o", "command=").Output()
	cmd := strings.TrimSpace(string(out))
	if err != nil || cmd == "" {
		res.Stopped = true // already gone
		return res, nil
	}
	if !isClaudeCommand(cmd) {
		return res, fmt.Errorf("pid %d is not a claude process any more, so it was left alone", li.PID)
	}
	if protectedPID(li.PID) {
		return res, fmt.Errorf("this session is running ccs itself, so it was not stopped")
	}
	sig := syscall.SIGTERM
	if force {
		sig, res.Signal = syscall.SIGKILL, "KILL"
	}
	if err := syscall.Kill(li.PID, sig); err != nil {
		if err == syscall.ESRCH {
			res.Stopped = true
			return res, nil
		}
		return res, fmt.Errorf("could not signal pid %d: %v", li.PID, err)
	}
	for i := 0; i < 30; i++ {
		time.Sleep(100 * time.Millisecond)
		if err := syscall.Kill(li.PID, 0); err == syscall.ESRCH {
			res.Stopped = true
			return res, nil
		}
	}
	return res, nil
}
