package main

import (
	"bytes"
	"regexp"
)

var (
	commitHash   = regexp.MustCompile(`^[0-9a-f]{40}$`)
	prerequisite = regexp.MustCompile(`^-([0-9a-f]{40})(?: .*)?$`)
	bundleRef    = regexp.MustCompile(`^([0-9a-f]{40}) (.+)$`)
)

// parseBundle reads the header itself, so that git only ever sees the pack. A linear branch has exactly one prerequisite: its base.
func parseBundle(data []byte, req request) (base string, pack []byte, err error) {
	if !commitHash.MatchString(req.Commit) {
		return "", nil, refuse("bundle", "the commit of the request is not a hash")
	}
	header, pack, found := bytes.Cut(data, []byte("\n\n"))
	lines := bytes.Split(header, []byte("\n"))
	if !found || string(lines[0]) != "# v2 git bundle" {
		return "", nil, refuse("bundle", "it is not a bundle of version 2")
	}
	var bases, refs [][]byte
	for _, line := range lines[1:] {
		if m := prerequisite.FindSubmatch(line); m != nil {
			bases = append(bases, m[1])
		} else if m := bundleRef.FindSubmatch(line); m != nil {
			refs = append(refs, line)
		} else {
			return "", nil, refuse("bundle", "its header has a line that is neither a prerequisite nor a ref")
		}
	}
	if len(refs) != 1 {
		return "", nil, refuse("bundle", "it has %d refs, not one", len(refs))
	}
	if string(refs[0]) != req.Commit+" refs/judge/"+req.Task {
		return "", nil, refuse("bundle", "its ref is not refs/judge/<task> at the commit of the request")
	}
	if len(bases) != 1 {
		return "", nil, refuse("bundle", "it has %d prerequisites, not one", len(bases))
	}
	return string(bases[0]), pack, nil
}
