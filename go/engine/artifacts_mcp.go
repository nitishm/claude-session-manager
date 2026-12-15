package engine

import (
	"bytes"
	"encoding/json"
	"os"
	"regexp"
	"strings"
	"time"
)

// Pages published through the claude-artifacts MCP server (publish_files, publish_version, edit_version,
// create_from_type) leave no frame-link line. The tool call carries the title, files and slug, and its result
// carries the claude.ai link, so the two are matched by tool-use id. delete_artifact removes a page again.

var (
	mcpMark  = []byte("claude-artifacts__")
	mcpURL   = regexp.MustCompile(`"url":\s*\\?"(https://claude\.ai/artifact/[A-Za-z0-9]+)`)
	mcpTitle = regexp.MustCompile(`"title":\s*\\?"([^"\\]+)`)
	mcpSlug  = regexp.MustCompile(`"slug":\s*\\?"([0-9a-fA-F-]{8,})`)
	mcpGone  = regexp.MustCompile(`"deleted":\s*true`)
)

var mcpPublishers = map[string]bool{"publish_files": true, "publish_version": true, "edit_version": true, "create_from_type": true}

// mcpUse is a claude-artifacts tool call waiting for its result.
type mcpUse struct {
	tool  string
	title string // title given in the call; republishing leaves it out
	slug  string
	file  string // the page's index.html on disk, when the call named one
}

// mcpTracker follows claude-artifacts calls through one transcript.
type mcpTracker struct {
	pending map[string]mcpUse // tool-use id -> call
	slugs   map[string]string // artifact URL -> slug, so a delete can find the page
}

type mcpLine struct {
	Timestamp string `json:"timestamp"`
	Message   struct {
		Content []struct {
			Type      string          `json:"type"`
			ID        string          `json:"id"`
			Name      string          `json:"name"`
			ToolUseID string          `json:"tool_use_id"`
			Input     json.RawMessage `json:"input"`
			Content   json.RawMessage `json:"content"`
		} `json:"content"`
	} `json:"message"`
}

// wants reports whether a transcript line is worth parsing: a claude-artifacts call, or the result of one.
func (m *mcpTracker) wants(line []byte) bool {
	if bytes.Contains(line, mcpMark) {
		return true
	}
	for id := range m.pending {
		if bytes.Contains(line, []byte(id)) {
			return true
		}
	}
	return false
}

// mcpResultText joins the text blocks of a tool result, which is a string or a list of {type, text}.
func mcpResultText(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	var parts []struct {
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &parts) != nil {
		return ""
	}
	var b strings.Builder
	for _, p := range parts {
		b.WriteString(p.Text)
		b.WriteByte('\n')
	}
	return b.String()
}

// track reads one line and adds, or removes, pages in out.
func (m *mcpTracker) track(line []byte, out *[]Artifact, seen map[string]bool) {
	var d mcpLine
	if json.Unmarshal(line, &d) != nil {
		return
	}
	if m.pending == nil {
		m.pending, m.slugs = map[string]mcpUse{}, map[string]string{}
	}
	for _, b := range d.Message.Content {
		switch b.Type {
		case "tool_use":
			tool := strings.TrimPrefix(b.Name, "mcp__claude-artifacts__")
			if tool == b.Name || !(mcpPublishers[tool] || tool == "delete_artifact") {
				continue
			}
			var in struct {
				Title string `json:"title"`
				Slug  string `json:"slug"`
				Files []struct {
					As   string `json:"as"`
					Path string `json:"path"`
				} `json:"files"`
			}
			json.Unmarshal(b.Input, &in)
			u := mcpUse{tool: tool, title: in.Title, slug: in.Slug}
			for _, f := range in.Files {
				if f.As == "index.html" {
					u.file = f.Path
				}
			}
			m.pending[b.ID] = u
		case "tool_result":
			u, ok := m.pending[b.ToolUseID]
			if !ok {
				continue
			}
			delete(m.pending, b.ToolUseID)
			text := mcpResultText(b.Content)
			if u.tool == "delete_artifact" {
				m.forget(text, u.slug, out)
				continue
			}
			url := mcpURL.FindStringSubmatch(text)
			if url == nil {
				continue
			}
			if s := mcpSlug.FindStringSubmatch(text); s != nil {
				m.slugs[url[1]] = s[1]
			}
			if seen[url[1]] {
				continue
			}
			seen[url[1]] = true
			title := u.title
			if title == "" {
				if t := mcpTitle.FindStringSubmatch(text); t != nil {
					title = t[1]
				}
			}
			title = Clean(title, timelineTextCh)
			if title == "" {
				title = "Untitled artifact"
			}
			a := Artifact{Title: title, URL: url[1]}
			if t, err := time.Parse(time.RFC3339, d.Timestamp); err == nil {
				a.At = t
			}
			if st, err := os.Stat(u.file); err == nil && !st.IsDir() {
				a.File = u.file
			}
			*out = append(*out, a)
		}
	}
}

// forget drops the page a successful delete_artifact call removed.
func (m *mcpTracker) forget(text, slug string, out *[]Artifact) {
	if !mcpGone.MatchString(text) {
		return
	}
	if s := mcpSlug.FindStringSubmatch(text); s != nil {
		slug = s[1]
	}
	if slug == "" {
		return
	}
	kept := (*out)[:0]
	for _, a := range *out {
		if m.slugs[a.URL] != slug {
			kept = append(kept, a)
		}
	}
	*out = kept
}
