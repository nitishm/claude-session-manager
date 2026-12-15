package engine

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeRex writes a stand-in rex CLI that appends its arguments to a log and prints canned output, and
// points CCS_REX_BIN at it. outs maps the first two arguments ("block ls") to the output; "" is the default.
// It returns the log path.
func fakeRex(t *testing.T, outs map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	log := filepath.Join(dir, "args.log")
	var cases strings.Builder
	i := 0
	for k, v := range outs {
		if k == "" {
			continue
		}
		f := filepath.Join(dir, "out"+string(rune('a'+i)))
		i++
		if err := os.WriteFile(f, []byte(v+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if strings.HasPrefix(v, "FAIL:") {
			cases.WriteString("  \"" + k + "\") echo '" + strings.TrimPrefix(v, "FAIL:") + "' >&2; exit 1 ;;\n")
			continue
		}
		cases.WriteString("  \"" + k + "\") cat " + f + " ;;\n")
	}
	def := filepath.Join(dir, "default")
	os.WriteFile(def, []byte(outs[""]), 0o644)
	script := "#!/bin/sh\nprintf '%s\\n' \"$*\" >> " + log + "\ncase \"$1 $2\" in\n" + cases.String() + "  *) cat " + def + " ;;\nesac\n"
	bin := filepath.Join(dir, "rex")
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CCS_REX_BIN", bin)
	return log
}

func readLog(t *testing.T, p string) []string {
	t.Helper()
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	return strings.Split(strings.TrimSpace(string(b)), "\n")
}

func TestIsRexHost(t *testing.T) {
	for name, want := range map[string]bool{"Rex": true, "Rex Server": true, "Ghostty": false, "Zed": false, "Rexample": false, "": false} {
		if got := isRexHost(name); got != want {
			t.Errorf("isRexHost(%q) = %v, want %v", name, got, want)
		}
	}
}

func TestParseRexBlockList(t *testing.T) {
	bs, err := parseRexBlockList([]byte(`{"blocks":[{"block_id":"block:a","window_id":"window:w","owner":"client:c"},{"block_id":""},{"block_id":"block:b"}]}`))
	if err != nil || len(bs) != 2 || bs[0].ID != "block:a" || bs[0].Window != "window:w" || bs[0].Owner != "client:c" || bs[1].ID != "block:b" {
		t.Fatalf("got %+v, %v", bs, err)
	}
	if _, err := parseRexBlockList([]byte("not json")); err == nil {
		t.Error("want an error for bad JSON")
	}
}

func TestParseRexTitle(t *testing.T) {
	title, pid, err := parseRexTitle([]byte(`{"title":"✳ fix login","owner":{"pid":42,"name":"claude"}}`))
	if err != nil || title != "✳ fix login" || pid != 42 {
		t.Fatalf("got %q %d %v", title, pid, err)
	}
	title, pid, err = parseRexTitle([]byte(`{"title":"","owner":null}`))
	if err != nil || title != "" || pid != 0 {
		t.Fatalf("null owner: got %q %d %v", title, pid, err)
	}
}

func TestMatchRexBlock(t *testing.T) {
	bs := []rexBlock{
		{ID: "block:1", Title: "zsh", PID: 10},
		{ID: "block:2", Title: "✳ fix login", PID: 20},
		{ID: "block:3", Title: "◐ other work", PID: 30},
	}
	if got, _ := matchRexBlock(bs, 30, "fix login"); got.ID != "block:3" {
		t.Errorf("pid should win over title, got %q", got.ID)
	}
	if got, _ := matchRexBlock(bs, 999, "Fix Login"); got.ID != "block:2" {
		t.Errorf("title fallback (status glyph ignored), got %q", got.ID)
	}
	if got, ok := matchRexBlock(bs, 0, "nothing"); ok {
		t.Errorf("no match expected, got %q", got.ID)
	}
}

func TestRexBlocksReadsEverySession(t *testing.T) {
	log := fakeRex(t, map[string]string{
		"ls -q":      "session:s1\nsession:s2",
		"block ls":   `{"blocks":[{"block_id":"block:1","window_id":"window:w","owner":"client:c"}]}`,
		"block call": `{"title":"✳ fix login","owner":{"pid":7},"child":{"pid":3},"foreground":{"pid":7},"ancestors":[{"pid":4},{"pid":3}]}`,
	})
	bs, err := rexBlocks()
	if err != nil {
		t.Fatal(err)
	}
	// the same canned block list comes back for both sessions, so two blocks are read
	if len(bs) != 2 || bs[0].ID != "block:1" || bs[0].PID != 7 || bs[0].Title != "✳ fix login" ||
		bs[0].Session != "session:s1" || bs[0].Window != "window:w" || bs[0].Owner != "client:c" {
		t.Fatalf("got %+v", bs)
	}
	want := []string{
		"ls -q",
		"block ls -s session:s1 --json",
		"block call -s session:s1 -b block:1 title",
		"block call -s session:s1 -b block:1 process",
		"block ls -s session:s2 --json",
		"block call -s session:s2 -b block:1 title",
		"block call -s session:s2 -b block:1 process",
	}
	got := readLog(t, log)
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("rex calls\n got %v\nwant %v", got, want)
	}
}

func TestMatchRexBlockByProcess(t *testing.T) {
	bs := []rexBlock{
		{ID: "block:1", Procs: []int{10, 11}},
		{ID: "block:2", Procs: []int{20, 21, 22}}, // the title was never set; claude is the foreground program
	}
	if got, _ := matchRexBlock(bs, 21, "no such title"); got.ID != "block:2" {
		t.Errorf("process match, got %q", got.ID)
	}
	if got, ok := matchRexBlock(bs, 99, "no such title"); ok {
		t.Errorf("no match expected, got %q", got.ID)
	}
}

func TestParseRexProcs(t *testing.T) {
	ps, err := parseRexProcs([]byte(`{"child":{"pid":3},"foreground":{"pid":7},"ancestors":[{"pid":4},{"pid":3}]}`))
	if err != nil || len(ps) != 4 || ps[0] != 7 {
		t.Fatalf("got %v, %v", ps, err)
	}
	if ps, err := parseRexProcs([]byte(`{"title":"x"}`)); err != nil || len(ps) != 0 {
		t.Fatalf("no process info: got %v, %v", ps, err)
	}
}

func TestRexRunArguments(t *testing.T) {
	log := fakeRex(t, nil)
	if err := rexRun("/work/dir", "my session", "claude --resume abc"); err != nil {
		t.Fatal(err)
	}
	want := "run --interactive --keep-open --json --cwd /work/dir --label my session -- sh -c claude --resume abc"
	if got := readLog(t, log)[0]; got != want {
		t.Errorf("rex run args\n got %q\nwant %q", got, want)
	}
}

func TestRexRunShowsTheNewTab(t *testing.T) {
	log := fakeRex(t, map[string]string{
		"run --interactive": `{"window_id":"window:w","block_ids":["block:n"]}`,
		"block inspect":     `{"session_id":"session:s","block":{"block_id":"block:n","window_id":"window:w","owner":"client:c"}}`,
	})
	if err := rexRun("/d", "lbl", "claude"); err != nil {
		t.Fatal(err)
	}
	calls := readLog(t, log)
	if len(calls) != 3 || calls[1] != "block inspect block:n --json" ||
		calls[2] != "-C client:c do session.select session_id=session:s window_id=window:w" {
		t.Errorf("unexpected rex calls: %v", calls)
	}
}

func TestParseRexRun(t *testing.T) {
	if id, err := parseRexRun([]byte(`{"block_ids":["block:a","block:b"]}`)); err != nil || id != "block:a" {
		t.Errorf("got %q, %v", id, err)
	}
	if _, err := parseRexRun([]byte(`{"block_ids":[]}`)); err == nil {
		t.Error("want an error when no block is reported")
	}
}

func TestRexShell(t *testing.T) {
	log := fakeRex(t, nil)
	if err := rexShell("/tmp/x"); err != nil {
		t.Fatal(err)
	}
	if got := readLog(t, log)[0]; got != "window new --cwd /tmp/x" {
		t.Errorf("unexpected rex call: %q", got)
	}
}

func TestRexFocusDrivesTheApp(t *testing.T) {
	log := fakeRex(t, nil)
	blk := rexBlock{ID: "block:9", Session: "session:s", Window: "window:w", Owner: "client:c"}
	if err := rexFocus(blk); err != nil {
		t.Fatal(err)
	}
	calls := readLog(t, log)
	if len(calls) != 1 || calls[0] != "-C client:c do session.select session_id=session:s window_id=window:w" {
		t.Errorf("unexpected rex calls: %v", calls)
	}
}

func TestRexFocusFallsBackWhenAppRefuses(t *testing.T) {
	log := fakeRex(t, map[string]string{"-C client:c": "FAIL:Rex.app is not accepting actions"})
	blk := rexBlock{ID: "block:9", Session: "session:s", Window: "window:w", Owner: "client:c"}
	if err := rexFocus(blk); err != nil {
		t.Fatal(err)
	}
	calls := readLog(t, log)
	if len(calls) != 2 || calls[1] != "focus block:9" {
		t.Errorf("want the app action then a plain focus, got %v", calls)
	}
}

func TestRexFocusWithoutOwnerUsesPlainFocus(t *testing.T) {
	log := fakeRex(t, nil)
	if err := rexFocus(rexBlock{ID: "block:9"}); err != nil {
		t.Fatal(err)
	}
	if calls := readLog(t, log); len(calls) != 1 || calls[0] != "focus block:9" {
		t.Errorf("unexpected rex calls: %v", calls)
	}
}

func TestRexErrorsAreReported(t *testing.T) {
	t.Setenv("CCS_REX_BIN", filepath.Join(t.TempDir(), "missing"))
	if err := rexRun("", "", "true"); err == nil || !strings.Contains(err.Error(), "rex not found") {
		t.Errorf("want a rex-not-found error, got %v", err)
	}
	dir := t.TempDir()
	bin := filepath.Join(dir, "rex")
	os.WriteFile(bin, []byte("#!/bin/sh\necho 'no such block' >&2\nexit 3\n"), 0o755)
	t.Setenv("CCS_REX_BIN", bin)
	if err := rexFocus(rexBlock{ID: "block:x"}); err == nil || !strings.Contains(err.Error(), "no such block") {
		t.Errorf("want rex's message in the error, got %v", err)
	}
}

func TestTerminalPrefersEnv(t *testing.T) {
	t.Setenv("CCS_TERMINAL", "")
	t.Setenv("TERM_PROGRAM", "rex")
	if got := terminal(); got != "rex" {
		t.Errorf("terminal() = %q, want rex", got)
	}
}
