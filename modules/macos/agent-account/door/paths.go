package main

import (
	"bytes"
	"errors"
	"path"
	"regexp"
	"strings"
)

const maxPath = 200

var (
	// No backtick: the footer puts paths between two of them.
	plainPath = regexp.MustCompile("^[ -9;-\\[\\]-_a-~]+$")
	testPath  = regexp.MustCompile(`(?i:(^|/)(tests?|__tests__|e2e)/|[._](test|spec)\.[^/]+$)|Test\.php$`)
	// Protected in every project, in any folder, as a file or as a folder.
	builtIn = []string{
		".*", "claude*.md", "agents.md", "gemini.md", "package.json", "composer.*", "dockerfile*", "docker-compose*", "compose.*", "*.sh",
		"*.lock", "*.lockb", "*-lock.json", "*-lock.yaml", "npm-shrinkwrap.json", "go.sum", "gradle.lockfile", "packages.lock.json",
	}
	errPattern = errors.New("not a pattern")
)

// pattern is one line of .github/agent-protected, see docs/dev/agent-tasks.md.
type pattern struct {
	glob                 string
	open, existing, root bool
}

// parseProtected fails on a line that it does not understand, and on a list that protects nothing.
func parseProtected(text string) (list []pattern, err error) {
	protects := false
	for line := range strings.Lines(text) {
		line = strings.ToLower(strings.TrimSpace(line))
		if line == "" || line[0] == '#' {
			continue
		}
		var p pattern
		line, p.open = strings.CutPrefix(line, "!")
		if !p.open {
			line, p.existing = strings.CutPrefix(line, "existing:")
		}
		p.root = strings.Contains(line, "/")
		p.glob = strings.TrimSuffix(line, "/")
		_, bad := path.Match(p.glob, "")
		if bad != nil || !plainPath.MatchString(p.glob) || strings.ContainsAny(p.glob, " ,#![]{}") ||
			strings.Contains(p.glob, "**") || path.Clean("/"+p.glob) != "/"+p.glob || p.open && !p.root {
			return nil, errPattern
		}
		protects = protects || !p.open
		list = append(list, p)
	}
	if !protects {
		return nil, errPattern
	}
	return list, nil
}

// matches compares a rooted pattern with the path and every folder above it, any other with each part of the path.
func (p pattern) matches(lower string) bool {
	parts := strings.Split(lower, "/")
	for i, part := range parts {
		if p.root {
			part = strings.Join(parts[:i+1], "/")
		}
		if ok, _ := path.Match(p.glob, part); ok && (!p.open || i == len(parts)-1) {
			return true
		}
	}
	return false
}

// isProtected: the last line that matches counts, but no line opens what is built in.
func isProtected(name string, existing bool, list []pattern) bool {
	lower := strings.ToLower(name)
	for _, glob := range builtIn {
		if (pattern{glob: glob}).matches(lower) {
			return true
		}
	}
	protected := false
	for _, p := range list {
		if (existing || !p.existing) && p.matches(lower) {
			protected = !p.open
		}
	}
	return protected
}

// checkPath returns what is wrong with a path, whatever the change.
func checkPath(name string) string {
	if len(name) > maxPath || !plainPath.MatchString(name) {
		return "is too long or has a character other than plain ASCII, or one of \\ : `"
	}
	return ""
}

// listTree returns path to mode of a commit, folders included.
func listTree(r repo, commit string) (map[string]string, error) {
	out, err := r.run(nil, "ls-tree", "-r", "-t", "-z", commit)
	if err != nil {
		return nil, r.refuse("paths", "the files of main cannot be listed")
	}
	modes := map[string]string{}
	for record := range bytes.SplitSeq(bytes.TrimSuffix(out, []byte{0}), []byte{0}) {
		meta, name, _ := strings.Cut(string(record), "\t")
		modes[name], _, _ = strings.Cut(meta, " ")
	}
	return modes, nil
}
