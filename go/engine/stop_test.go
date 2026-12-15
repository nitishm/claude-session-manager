package engine

import (
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// fakeClaude starts a shell script named "claude" that sleeps, so ps shows a claude command line.
func fakeClaude(t *testing.T, trap string) *exec.Cmd {
	t.Helper()
	dir := t.TempDir()
	bin := filepath.Join(dir, "claude")
	os.WriteFile(bin, []byte("#!/bin/sh\n"+trap+"while :; do sleep 1; done\n"), 0o755)
	c := exec.Command(bin)
	if err := c.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Process.Kill(); c.Wait() })
	time.Sleep(200 * time.Millisecond)
	return c
}

func TestIsClaudeCommand(t *testing.T) {
	for in, want := range map[string]bool{
		"/Users/x/.local/bin/claude --resume abc": true,
		"claude":                       true,
		"/bin/sh /tmp/x/claude":        true,
		"/usr/bin/vim notes-claude.md": false,
		"/bin/zsh -l":                  false,
		"/opt/claude-helper --x":       false,
	} {
		if got := isClaudeCommand(in); got != want {
			t.Errorf("%q = %v, want %v", in, got, want)
		}
	}
}

func TestStopSessionTerm(t *testing.T) {
	c := fakeClaude(t, "")
	go c.Wait()
	e := &Engine{}
	res, err := e.StopSession(LiveInfo{PID: c.Process.Pid}, false)
	if err != nil || !res.Stopped || res.Signal != "TERM" {
		t.Fatalf("got %+v, %v", res, err)
	}
}

func TestStopSessionForceWhenTermIsIgnored(t *testing.T) {
	c := fakeClaude(t, "trap '' TERM\n")
	go c.Wait()
	e := &Engine{}
	res, err := e.StopSession(LiveInfo{PID: c.Process.Pid}, false)
	if err != nil || res.Stopped {
		t.Fatalf("a process that ignores TERM should still be running, got %+v, %v", res, err)
	}
	res, err = e.StopSession(LiveInfo{PID: c.Process.Pid}, true)
	if err != nil || !res.Stopped || res.Signal != "KILL" {
		t.Fatalf("force: got %+v, %v", res, err)
	}
}

func TestStopSessionLeavesOtherProcessesAlone(t *testing.T) {
	c := exec.Command("sleep", "30")
	if err := c.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { c.Process.Kill(); c.Wait() }()
	e := &Engine{}
	if _, err := e.StopSession(LiveInfo{PID: c.Process.Pid}, true); err == nil {
		t.Error("a non-claude process must not be signalled")
	}
	if err := syscall.Kill(c.Process.Pid, 0); err != nil {
		t.Error("the non-claude process was killed")
	}
}

func TestStopSessionGoneAndSelf(t *testing.T) {
	e := &Engine{}
	if res, err := e.StopSession(LiveInfo{PID: 999999}, false); err != nil || !res.Stopped {
		t.Errorf("a missing process counts as stopped, got %+v, %v", res, err)
	}
	if _, err := e.StopSession(LiveInfo{PID: 0}, false); err == nil {
		t.Error("pid 0 must be refused")
	}
	if !protectedPID(os.Getpid()) {
		t.Error("the test's own pid must be protected")
	}
}
