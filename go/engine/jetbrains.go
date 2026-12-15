package engine

import (
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

// Sessions started by a JetBrains IDE's agent (GoLand's "air" helper) have no terminal. Their helper process
// lives under ~/Library/Caches/JetBrains/<Product><version>/ and is not inside an app bundle, so hostOf
// cannot see the IDE. The product is read from that path instead.

var jetbrainsRe = regexp.MustCompile(`/JetBrains/([A-Za-z]+)\d{4}\.\d+`)

// jetbrainsApps maps a cache folder's product name to the app's display name when they differ.
var jetbrainsApps = map[string]string{
	"IntelliJIdea":  "IntelliJ IDEA",
	"IdeaIC":        "IntelliJ IDEA CE",
	"AndroidStudio": "Android Studio",
	"RustRover":     "RustRover",
	"DataGrip":      "DataGrip",
}

// jetbrainsFromCommand returns the IDE app name for a command line that runs from a JetBrains cache
// folder, such as "GoLand", or "" when it does not.
func jetbrainsFromCommand(cmd string) string {
	m := jetbrainsRe.FindStringSubmatch(cmd)
	if m == nil {
		return ""
	}
	if n, ok := jetbrainsApps[m[1]]; ok {
		return n
	}
	return m[1]
}

// jetbrainsHost walks up from pid and returns the JetBrains IDE whose helper holds the process, or "".
func jetbrainsHost(pid int) string {
	for i := 0; i < 16 && pid > 1; i++ {
		out, err := exec.Command("ps", "-o", "ppid=,command=", "-p", strconv.Itoa(pid)).Output()
		line := strings.TrimSpace(string(out))
		if err != nil || line == "" {
			return ""
		}
		ppid, cmd, _ := strings.Cut(line, " ")
		if n := jetbrainsFromCommand(cmd); n != "" {
			return n
		}
		next, err := strconv.Atoi(strings.TrimSpace(ppid))
		if err != nil {
			return ""
		}
		pid = next
	}
	return ""
}
