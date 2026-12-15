package engine

import "testing"

func TestJetbrainsFromCommand(t *testing.T) {
	for in, want := range map[string]string{
		"/Users/x/Library/Caches/JetBrains/GoLand2026.3/air/bin/air-session-1/air-session --session-dir /x": "GoLand",
		"/Users/x/Library/Caches/JetBrains/IntelliJIdea2026.3/air/air-session host":                         "IntelliJ IDEA",
		"/Users/x/Library/Caches/JetBrains/PyCharm2025.2/foo":                                               "PyCharm",
		"/Users/x/.local/bin/claude --session-id abc":                                                       "",
		"/Users/x/Library/Application Support/JetBrains/Daemon/bundles/current/jetbrainsd.app/x":            "",
	} {
		if got := jetbrainsFromCommand(in); got != want {
			t.Errorf("%q -> %q, want %q", in, got, want)
		}
	}
}
