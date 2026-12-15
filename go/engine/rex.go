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
	ID      string
	Session string // the Rex session the block is in
	Window  string // the tab (Rex "window") the block is in
	Owner   string // the Rex app client that shows it
	Title   string
	PID     int   // the program that set the title; 0 when none did
	Procs   []int // the shell, its ancestors and the foreground program in the block
}

// parseRexBlockList reads the blocks out of `rex block ls --json`. Session is filled in by the caller.
func parseRexBlockList(b []byte) ([]rexBlock, error) {
	var d struct {
		Blocks []struct {
			ID     string `json:"block_id"`
			Window string `json:"window_id"`
			Owner  string `json:"owner"`
		} `json:"blocks"`
	}
	if err := json.Unmarshal(b, &d); err != nil {
		return nil, fmt.Errorf("rex: unreadable block list: %v", err)
	}
	bs := make([]rexBlock, 0, len(d.Blocks))
	for _, x := range d.Blocks {
		if x.ID != "" {
			bs = append(bs, rexBlock{ID: x.ID, Window: x.Window, Owner: x.Owner})
		}
	}
	return bs, nil
}

// parseRexProcs reads the pids out of the result of `rex block call process`.
func parseRexProcs(b []byte) ([]int, error) {
	var d struct {
		Child *struct {
			PID int `json:"pid"`
		} `json:"child"`
		Foreground *struct {
			PID int `json:"pid"`
		} `json:"foreground"`
		Ancestors []struct {
			PID int `json:"pid"`
		} `json:"ancestors"`
	}
	if err := json.Unmarshal(b, &d); err != nil {
		return nil, fmt.Errorf("rex: unreadable process info: %v", err)
	}
	var ps []int
	if d.Foreground != nil {
		ps = append(ps, d.Foreground.PID)
	}
	if d.Child != nil {
		ps = append(ps, d.Child.PID)
	}
	for _, a := range d.Ancestors {
		ps = append(ps, a.PID)
	}
	return ps, nil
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
		listed, err := parseRexBlockList(out)
		if err != nil {
			return nil, err
		}
		for _, blk := range listed {
			o, err := rex("block", "call", "-s", sid, "-b", blk.ID, "title")
			if err != nil {
				continue
			}
			if blk.Title, blk.PID, err = parseRexTitle(o); err != nil {
				continue
			}
			if po, err := rex("block", "call", "-s", sid, "-b", blk.ID, "process"); err == nil {
				blk.Procs, _ = parseRexProcs(po)
			}
			blk.Session = sid
			bs = append(bs, blk)
		}
	}
	return bs, nil
}

// matchRexBlock returns the block run by pid (the program that set its title, else any program
// running in it), else the one whose title is one of names.
func matchRexBlock(bs []rexBlock, pid int, names ...string) (rexBlock, bool) {
	if pid > 0 {
		for _, b := range bs {
			if b.PID == pid {
				return b, true
			}
		}
		for _, b := range bs {
			for _, p := range b.Procs {
				if p == pid {
					return b, true
				}
			}
		}
	}
	lines := make([]string, 0, len(bs))
	for _, b := range bs {
		lines = append(lines, b.ID+"\t"+b.Title)
	}
	id := matchTerminal(lines, names...)
	for _, b := range bs {
		if id != "" && b.ID == id {
			return b, true
		}
	}
	return rexBlock{}, false
}

// raiseRex brings the Rex app to the front. Best effort: the app may already be in front.
func raiseRex() { exec.Command("open", "-a", "Rex").Run() }

// rexFocus shows a block's tab and brings the Rex app forward. It asks the Rex app to switch tab, which needs
// "Remote Control" turned on in Rex's Settings > General. Without it, it falls back to `rex focus`, which moves
// the server's active tab but may leave the app showing the old one.
func rexFocus(b rexBlock) error {
	if b.Owner != "" && b.Session != "" && b.Window != "" {
		if _, err := rex("-C", b.Owner, "do", "session.select", "session_id="+b.Session, "window_id="+b.Window); err == nil {
			raiseRex()
			return nil
		}
	}
	if _, err := rex("focus", b.ID); err != nil {
		return err
	}
	raiseRex()
	return nil
}

// parseRexRun reads the id of the first block out of `rex run --json`.
func parseRexRun(b []byte) (string, error) {
	var d struct {
		Blocks []string `json:"block_ids"`
	}
	if err := json.Unmarshal(b, &d); err != nil || len(d.Blocks) == 0 {
		return "", fmt.Errorf("rex: no block in the run result")
	}
	return d.Blocks[0], nil
}

// rexInspect finds the session, tab and app client of a block.
func rexInspect(id string) (rexBlock, error) {
	out, err := rex("block", "inspect", id, "--json")
	if err != nil {
		return rexBlock{}, err
	}
	var d struct {
		Session string `json:"session_id"`
		Block   struct {
			ID     string `json:"block_id"`
			Window string `json:"window_id"`
			Owner  string `json:"owner"`
		} `json:"block"`
	}
	if err := json.Unmarshal(out, &d); err != nil {
		return rexBlock{}, fmt.Errorf("rex: unreadable block: %v", err)
	}
	return rexBlock{ID: id, Session: d.Session, Window: d.Block.Window, Owner: d.Block.Owner}, nil
}

// showNew switches the Rex app to the tab that holds a new block. Opening a tab only makes it the server's
// active one, so the app is asked to show it. Failing to find the block is not an error: the tab exists,
// so the app is just raised.
func showNew(blockID string) {
	if blk, err := rexInspect(blockID); err == nil {
		if rexFocus(blk) == nil {
			return
		}
	}
	raiseRex()
}

// rexRun opens cmd in a new Rex tab and shows it. dir is the starting folder ("" for Rex's default), label
// names the tab. The tab stays open after cmd exits so its output can be read.
func rexRun(dir, label, cmd string) error {
	args := []string{"run", "--interactive", "--keep-open", "--json"}
	if dir != "" {
		args = append(args, "--cwd", dir)
	}
	if label != "" {
		args = append(args, "--label", label)
	}
	args = append(args, "--", "sh", "-c", cmd)
	out, err := rex(args...)
	if err != nil {
		return err
	}
	if id, err := parseRexRun(out); err == nil {
		showNew(id)
	} else {
		raiseRex()
	}
	return nil
}

// rexShell opens a plain shell in a new Rex tab.
func rexShell(dir string) error {
	args := []string{"window", "new"}
	if dir != "" {
		args = append(args, "--cwd", dir)
	}
	if _, err := rex(args...); err != nil {
		return err
	}
	raiseRex()
	return nil
}
