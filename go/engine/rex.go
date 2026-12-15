package engine

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Rex support. Rex is a terminal multiplexer app; its CLI (`rex`) opens tabs, focuses blocks and reports each
// block's title and the pid of the program that set it. A "window" in Rex is a tab, a "block" is a terminal.

// rexBin finds the rex CLI: CCS_REX_BIN, then PATH, then the folder Rex installs it in. A daemon started
// from Finder has no shell PATH, so the install folder is checked too.
func rexBin() (string, bool) {
	if p := os.Getenv("CCS_REX_BIN"); p != "" {
		return p, fileExists(p)
	}
	if p, err := exec.LookPath("rex"); err == nil {
		return p, true
	}
	var dirs []string
	if d := os.Getenv("REX_BIN_DIR"); d != "" {
		dirs = append(dirs, d)
	}
	if home, err := os.UserHomeDir(); err == nil {
		dirs = append(dirs, filepath.Join(home, "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS"))
	}
	for _, d := range dirs {
		if p := filepath.Join(d, "rex"); fileExists(p) {
			return p, true
		}
	}
	return "", false
}

// isRexHost reports whether an app bundle name from hostOf is Rex. Terminals run under the Rex server bundle.
func isRexHost(name string) bool { return name == "Rex" || strings.HasPrefix(name, "Rex ") }

// rex runs the rex CLI and returns its stdout. A failure carries rex's own message.
func rex(args ...string) ([]byte, error) {
	bin, ok := rexBin()
	if !ok {
		return nil, fmt.Errorf("rex not found: put it on PATH or set CCS_REX_BIN")
	}
	out, err := exec.Command(bin, args...).Output()
	if err != nil {
		msg := err.Error()
		if ee, ok := err.(*exec.ExitError); ok && len(ee.Stderr) > 0 {
			msg = strings.TrimSpace(string(ee.Stderr))
		}
		return nil, fmt.Errorf("rex: %s", msg)
	}
	return out, nil
}

// rexBlock is one Rex terminal: its id, the title a program set, and the pid of the program that set it.
type rexBlock struct {
	ID    string
	Title string
	PID   int
}

// parseRexBlockIDs reads the ids out of `rex block ls --json`.
func parseRexBlockIDs(b []byte) ([]string, error) {
	var d struct {
		Blocks []struct {
			ID string `json:"block_id"`
		} `json:"blocks"`
	}
	if err := json.Unmarshal(b, &d); err != nil {
		return nil, fmt.Errorf("rex: unreadable block list: %v", err)
	}
	ids := make([]string, 0, len(d.Blocks))
	for _, x := range d.Blocks {
		if x.ID != "" {
			ids = append(ids, x.ID)
		}
	}
	return ids, nil
}

// parseRexTitle reads the result of `rex block call title`.
func parseRexTitle(b []byte) (title string, pid int, err error) {
	var d struct {
		Title string `json:"title"`
		Owner *struct {
			PID int `json:"pid"`
		} `json:"owner"`
	}
	if err = json.Unmarshal(b, &d); err != nil {
		return "", 0, fmt.Errorf("rex: unreadable title: %v", err)
	}
	if d.Owner != nil {
		pid = d.Owner.PID
	}
	return d.Title, pid, nil
}

// rexSessions lists the ids of every Rex session.
func rexSessions() ([]string, error) {
	out, err := rex("ls", "-q")
	if err != nil {
		return nil, err
	}
	var ids []string
	for _, l := range strings.Split(string(out), "\n") {
		if l = strings.TrimSpace(l); l != "" {
			ids = append(ids, l)
		}
	}
	return ids, nil
}

// rexBlocks lists every terminal in every Rex session with its title and owner pid. Blocks whose title
// cannot be read (not a terminal, or gone since the list) are skipped.
func rexBlocks() ([]rexBlock, error) {
	sessions, err := rexSessions()
	if err != nil {
		return nil, err
	}
	var bs []rexBlock
	for _, sid := range sessions {
		out, err := rex("block", "ls", "-s", sid, "--json")
		if err != nil {
			return nil, err
		}
		ids, err := parseRexBlockIDs(out)
		if err != nil {
			return nil, err
		}
		for _, id := range ids {
			o, err := rex("block", "call", "-s", sid, "-b", id, "title")
			if err != nil {
				continue
			}
			t, pid, err := parseRexTitle(o)
			if err != nil {
				continue
			}
			bs = append(bs, rexBlock{ID: id, Title: t, PID: pid})
		}
	}
	return bs, nil
}

// matchRexBlock returns the id of the block run by pid, else the one whose title is one of names. "" if none.
func matchRexBlock(bs []rexBlock, pid int, names ...string) string {
	if pid > 0 {
		for _, b := range bs {
			if b.PID == pid {
				return b.ID
			}
		}
	}
	lines := make([]string, 0, len(bs))
	for _, b := range bs {
		lines = append(lines, b.ID+"\t"+b.Title)
	}
	return matchTerminal(lines, names...)
}

// rexFocus selects a block (Rex switches to its tab) and brings the Rex app forward.
func rexFocus(id string) error {
	if _, err := rex("focus", id); err != nil {
		return err
	}
	exec.Command("open", "-a", "Rex").Run() // best effort: the app may be named differently or already in front
	return nil
}

// rexRun opens cmd in a new Rex tab. dir is the starting folder ("" for Rex's default), label names the tab.
// The tab stays open after cmd exits so its output can be read.
func rexRun(dir, label, cmd string) error {
	args := []string{"run", "--interactive", "--keep-open"}
	if dir != "" {
		args = append(args, "--cwd", dir)
	}
	if label != "" {
		args = append(args, "--label", label)
	}
	args = append(args, "--", "sh", "-c", cmd)
	_, err := rex(args...)
	return err
}

// rexShell opens a plain shell in a new Rex tab.
func rexShell(dir string) error {
	args := []string{"window", "new"}
	if dir != "" {
		args = append(args, "--cwd", dir)
	}
	_, err := rex(args...)
	return err
}
