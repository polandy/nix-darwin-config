package main

import (
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	maxFiles  = 60
	maxLines  = 3000
	maxBlob   = 512 << 10
	emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
	noObject  = "0000000000000000000000000000000000000000"
)

var hunk = regexp.MustCompile(`^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@`)

// change is one file or folder that a commit touches.
type change struct{ oldMode, newMode, hash, path string }

func (c change) folder() bool { return c.oldMode == "040000" || c.newMode == "040000" }

// mainFiles is what the door knows of the project's main.
type mainFiles struct {
	now, base map[string]string
	protected []pattern
}

func (m mainFiles) has(name string) bool { return m.now[name] != "" || m.base[name] != "" }

// checkChanges looks at every commit against its parent, because each becomes public. It returns the text for the footer.
func checkChanges(r repo, commits []commit, main mainFiles, words []string) (footer string, err error) {
	all := make([][]change, len(commits))
	spelling := map[string]string{}
	for _, names := range []map[string]string{main.now, main.base} {
		for name := range names {
			lower := strings.ToLower(name)
			if other, known := spelling[lower]; known && other != name {
				name = "" // Both are there already: neither may be touched.
			}
			spelling[lower] = name
		}
	}
	files := map[string]bool{}
	for i, c := range commits {
		if all[i], err = listChanges(r.upTo(maxList), c); err != nil {
			return "", err
		}
		for _, ch := range all[i] {
			// First, because the refusals below print the path.
			if hasWord(ch.path, words) {
				return "", refuse("words", "a path in %s contains a private word", c.hash)
			}
			problem := checkChange(ch, main)
			lower := strings.ToLower(ch.path)
			if other, known := spelling[lower]; problem == "" && known && other != ch.path {
				problem = "differs only in case from another path"
			}
			if problem != "" {
				return "", refuse("paths", "%s in %s %s", strconv.QuoteToASCII(ch.path[:min(len(ch.path), maxPath)]), c.hash, problem)
			}
			spelling[lower] = ch.path
			if !ch.folder() {
				files[ch.path] = true
			}
		}
		if len(files) > maxFiles {
			return "", refuse("size", "%d files are changed, more than %d", len(files), maxFiles)
		}
	}
	lines := 0
	for i, c := range commits {
		if err := checkSizes(r, c, all[i]); err != nil {
			return "", err
		}
		added, n, err := readDiff(r, c, all[i], maxLines-lines)
		if err != nil {
			return "", err
		}
		lines += n
		for j, ch := range all[i] {
			text := added[j].String()
			switch {
			case strings.Contains(text, "\x00") || !utf8.ValidString(text):
				return "", refuse("size", "%q in %s is not UTF-8 text", ch.path, c.hash)
			case hasWord(text, words):
				return "", refuse("words", "an added line of %q in %s contains a private word", ch.path, c.hash)
			}
		}
	}
	return writeFooter(len(commits), lines, slices.Sorted(maps.Keys(files)), main), nil
}

func listChanges(r repo, c commit) (list []change, err error) {
	// -t shows folders: without it an empty one would go out unseen.
	out, err := r.run(nil, "diff-tree", "-r", "-t", "--raw", "-z", "--no-abbrev", "--no-renames", c.parent, c.hash)
	if err != nil {
		return nil, r.refuse("size", "the changes of %s cannot be listed, or are too many", c.hash)
	}
	fields := strings.Split(string(out), "\x00")
	for ; len(fields) >= 3; fields = fields[2:] {
		meta := strings.Fields(strings.TrimPrefix(fields[0], ":"))
		if len(meta) != 5 {
			break
		}
		list = append(list, change{meta[0], meta[1], meta[3], fields[1]})
	}
	if len(fields) != 1 || fields[0] != "" {
		return nil, refuse("paths", "the changes of %s cannot be read", c.hash)
	}
	return list, nil
}

func checkChange(c change, main mainFiles) string {
	if problem := checkPath(c.path); problem != "" {
		return problem
	}
	if c.hash == emptyTree {
		return "is an empty folder"
	}
	for _, mode := range []string{c.oldMode, c.newMode} {
		if !slices.Contains([]string{"000000", "040000", "100644", "100755"}, mode) {
			return "is a link, a submodule or no plain file"
		}
	}
	if c.newMode == "100755" && main.now[c.path] != "100755" {
		return "is executable, but not on main"
	}
	if !c.folder() && isProtected(c.path, main.has(c.path), main.protected) {
		return "is protected"
	}
	return ""
}

// checkSizes keeps a large object from ever being read.
func checkSizes(r repo, c commit, list []change) error {
	stdin, files := "", []string{}
	for _, ch := range list {
		if !ch.folder() && ch.hash != noObject {
			stdin, files = stdin+ch.hash+"\n", append(files, ch.path)
		}
	}
	out, err := r.run([]byte(stdin), "cat-file", "--batch-check=%(objecttype) %(objectsize)")
	sizes := strings.Split(string(out), "\n")
	if err != nil || len(sizes) != len(files)+1 {
		return r.refuse("size", "the files of %s cannot be read", c.hash)
	}
	for i, name := range files {
		var size int
		if _, err := fmt.Sscanf(sizes[i], "blob %d", &size); err != nil || size > maxBlob {
			return refuse("size", "%q in %s has more than %d bytes", name, c.hash, maxBlob)
		}
	}
	return nil
}

// readDiff returns the added lines of each entry in list, and the number of lines added or removed; more than most are refused unread.
func readDiff(r repo, c commit, list []change, most int) (added []strings.Builder, lines int, err error) {
	bad := func() ([]strings.Builder, int, error) {
		return nil, 0, r.refuse("size", "the lines of %s cannot be compared", c.hash)
	}
	out, err := r.run(nil, "diff-tree", "-r", "-p", "-U0", "--text", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", c.parent, c.hash)
	if err != nil {
		return bad()
	}
	added = make([]strings.Builder, len(list))
	// Hunks are read by their counts: a line of a file can look like a header.
	at, minus, plus := -1, 0, 0
	next := func() {
		for at++; at < len(list) && list[at].folder(); at++ {
		}
	}
	for line := range strings.SplitSeq(strings.TrimSuffix(string(out), "\n"), "\n") {
		switch {
		case minus > 0 && strings.HasPrefix(line, "-"):
			minus--
		case minus == 0 && plus > 0 && strings.HasPrefix(line, "+"):
			plus--
			added[at].WriteString(line[1:] + "\n")
		case strings.HasPrefix(line, `\`):
		case minus > 0 || plus > 0:
			return bad()
		case strings.HasPrefix(line, "diff --git "):
			next()
		case strings.HasPrefix(line, "@@"):
			m := hunk.FindStringSubmatch(line)
			if m == nil || at < 0 || at >= len(list) {
				return bad()
			}
			minus, plus = count(m[1]), count(m[2])
			if lines += minus + plus; lines > most {
				return nil, 0, refuse("size", "more than %d lines are changed over all commits", maxLines)
			}
		}
	}
	if next(); at != len(list) || minus > 0 || plus > 0 {
		return bad()
	}
	return added, lines, nil
}

// count reads a number of a hunk's header; git leaves out a 1.
func count(s string) int {
	if s == "" {
		return 1
	}
	n, _ := strconv.Atoi(s)
	return n
}

func writeFooter(commits, lines int, files []string, main mainFiles) string {
	text := fmt.Sprintf("\n\n---\nCommits: %d, files: %d, changed lines: %d.\n\n%s:", commits, len(files), lines, footerTitle)
	none := " none"
	for _, name := range files {
		if main.has(name) && testPath.MatchString(name) {
			text, none = text+"\n- `"+name+"`", ""
		}
	}
	return text + none + "\n"
}
