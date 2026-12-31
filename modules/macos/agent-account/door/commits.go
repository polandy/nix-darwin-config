package main

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
)

const maxCommits = 30

var identity = regexp.MustCompile(`^agent <agent@localhost> [0-9]{1,10} [+-][0-9]{4}$`)

type commit struct{ hash, parent, message string }

// checkCommits walks from the request's commit back to base and returns the commits, oldest first.
func checkCommits(r repo, req request, base string) (commits []commit, err error) {
	if req.Commit == base {
		return nil, refuse("commits", "there are none")
	}
	next := req.Commit
	for n := 0; next != base; n++ {
		if n == maxCommits {
			return nil, refuse("commits", "there are more than %d, or they do not start at the bundle's prerequisite", maxCommits)
		}
		// Unlike `cat-file commit`, --batch does not follow a tag to its commit.
		out, err := r.upTo(maxCommit).run([]byte(next+"\n"), "cat-file", "--batch")
		if err != nil {
			return nil, r.refuse("commits", "%s cannot be read, or is too large", next)
		}
		head, raw, _ := strings.Cut(string(out), "\n")
		raw = strings.TrimSuffix(raw, "\n")
		if head != fmt.Sprintf("%s commit %d", next, len(raw)) {
			return nil, refuse("commits", "%s is not a commit", next)
		}
		c, problem := parseCommit(raw)
		if problem != "" {
			return nil, refuse("commits", "%s %s", next, problem)
		}
		c.hash, next = next, c.parent
		commits = append(commits, c)
	}
	slices.Reverse(commits)
	return commits, nil
}

// parseCommit returns parent and message of a raw commit, or what is wrong with it.
func parseCommit(raw string) (c commit, problem string) {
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
		return c, fmt.Sprintf("has %d parents, not one", parents)
	case strings.Join(names, " ") != "tree parent author committer":
		return c, "has other headers than tree, parent, author and committer"
	case !identity.MatchString(values[2]) || !identity.MatchString(values[3]):
		return c, "is not by agent <agent@localhost>"
	}
	line, ended := strings.CutSuffix(message, "\n")
	if !ended {
		return c, "has a message without a line end"
	}
	if problem := checkSubject(line); problem != "" {
		return c, "has a message that " + problem
	}
	return commit{parent: values[1], message: line}, ""
}
