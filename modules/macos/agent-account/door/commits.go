package main

import (
	"fmt"
	"regexp"
	"strings"
)

const maxCommits = 30

var (
	identity = regexp.MustCompile(`^agent <agent@localhost> [0-9]{1,10} [+-][0-9]{4}$`)
	subject  = regexp.MustCompile(`^(feat|fix|docs|refactor|test|chore|perf|style)(\([a-z0-9-]+\))?: [a-z][A-Za-z0-9 ,.'/_-]{0,90}$`)
)

func checkTitle(title string) error {
	if !subject.MatchString(title) {
		return refuse("title", "it must be one line like \"fix(scope): what it does\", in plain letters, without a sign such as # or @")
	}
	return nil
}

// checkCommits walks from the request's commit back to base.
func checkCommits(r repo, req request, base string) error {
	if req.Commit == base {
		return refuse("commits", "there are none")
	}
	next := req.Commit
	for n := 0; next != base; n++ {
		if n == maxCommits {
			return refuse("commits", "there are more than %d, or they do not start at the bundle's prerequisite", maxCommits)
		}
		// Unlike `cat-file commit`, --batch does not follow a tag to its commit.
		out, err := r.run([]byte(next+"\n"), "cat-file", "--batch")
		if err != nil {
			return r.refuse("commits", "%s cannot be read", next)
		}
		head, raw, _ := strings.Cut(string(out), "\n")
		raw = strings.TrimSuffix(raw, "\n")
		if head != fmt.Sprintf("%s commit %d", next, len(raw)) {
			return refuse("commits", "%s is not a commit", next)
		}
		parent, problem := parseCommit(raw)
		if problem != "" {
			return refuse("commits", "%s %s", next, problem)
		}
		next = parent
	}
	return nil
}

// parseCommit returns the only parent of a raw commit, or what is wrong with it.
func parseCommit(raw string) (parent, problem string) {
	header, message, _ := strings.Cut(raw, "\n\n")
	var names, values []string
	parents := 0
	for line := range strings.SplitSeq(header, "\n") {
		name, value, _ := strings.Cut(line, " ")
		names, values = append(names, name), append(values, value)
		if name == "parent" {
			parents++
		}
	}
	switch {
	case parents != 1:
		return "", fmt.Sprintf("has %d parents, not one", parents)
	case strings.Join(names, " ") != "tree parent author committer":
		return "", "has other headers than tree, parent, author and committer"
	case !identity.MatchString(values[2]) || !identity.MatchString(values[3]):
		return "", "is not by agent <agent@localhost>"
	}
	line, ended := strings.CutSuffix(message, "\n")
	if !ended || !subject.MatchString(line) {
		return "", "has a message that is not one line like \"fix(scope): what it does\""
	}
	return values[1], ""
}
