// agent-door: checks what a sandboxed agent wants to publish, see docs/dev/agent-tasks.md.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// refusal is the only error that leaves the program: the rule, and where it was broken. Of the request it names a commit or an escaped path at most.
type refusal struct{ rule, text string }

func (r refusal) Error() string { return "refused: " + r.rule + ": " + r.text }

func refuse(rule, format string, args ...any) error {
	return refusal{rule, fmt.Sprintf(format, args...)}
}

type options struct {
	owner                        uint
	projects, clones, quarantine string
	words                        []string
	git, off, request            string
	timeout                      time.Duration
}

func main() { os.Exit(run(os.Args[1:], os.Stdout)) }

// run prints a refusal, or "passes" and a line of JSON with what was checked, and returns the exit code.
func run(args []string, out io.Writer) int {
	var o options
	flags := flag.NewFlagSet("agent-door", flag.ContinueOnError)
	flags.UintVar(&o.owner, "owner", 0, "uid that must own the request file")
	flags.StringVar(&o.projects, "projects", "", "JSON file, project to GitHub repository")
	flags.StringVar(&o.clones, "clones", "", "directory with the door's bare clone of each project, <project>.git")
	flags.StringVar(&o.quarantine, "quarantine", "", "bare repository to make for the request; must not exist, stays for the caller")
	flags.Func("words", "file with private words, one per line; may be given more than once", func(file string) error {
		o.words = append(o.words, file)
		return nil
	})
	flags.StringVar(&o.git, "git", "", "absolute path of git")
	flags.StringVar(&o.off, "off", "", "file that switches the door off when it exists")
	flags.DurationVar(&o.timeout, "timeout", 2*time.Minute, "limit for the whole request")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() != 1 || !filepath.IsAbs(o.git) || !filepath.IsAbs(o.clones) || !filepath.IsAbs(o.quarantine) || !filepath.IsAbs(o.off) {
		fmt.Fprintln(os.Stderr, "agent-door: needs one request file, and absolute paths for -git, -clones, -quarantine and -off")
		return 2
	}
	o.request = flags.Arg(0)
	ctx, cancel := context.WithTimeout(context.Background(), o.timeout)
	defer cancel()
	req, err := check(ctx, o)
	if err != nil {
		fmt.Fprintln(out, err)
		return 1
	}
	result, err := json.Marshal(req)
	if err != nil {
		return 2
	}
	fmt.Fprintf(out, "passes\n%s\n", result)
	return 0
}

// check applies the rules in their order; the first one broken refuses the request. It returns what may be published.
func check(ctx context.Context, o options) (request, error) {
	if err := checkOff(o.off); err != nil {
		return request{}, err
	}
	data, err := readRequest(o.request, o.owner)
	if err != nil {
		return request{}, err
	}
	req, bundle, err := parseRequest(data)
	if err != nil {
		return request{}, err
	}
	if _, err := checkProject(o.projects, req); err != nil {
		return request{}, err
	}
	base, pack, err := parseBundle(bundle, req)
	if err != nil {
		return request{}, err
	}
	clone := repo{ctx: ctx, git: o.git, dir: filepath.Join(o.clones, req.Project+".git")}
	// Once, so that every rule sees the same main.
	out, err := clone.run(nil, "rev-parse", "--verify", "refs/heads/main^{commit}")
	if err != nil {
		return request{}, clone.refuse("project", "the door's clone has no main")
	}
	tip := strings.TrimSpace(string(out))
	if _, err := clone.run(nil, "merge-base", "--is-ancestor", base, tip); err != nil {
		return request{}, clone.refuse("bundle", "its prerequisite is not a commit of main")
	}
	quarantine := repo{ctx: ctx, git: o.git, dir: o.quarantine}
	if err := quarantine.unpack(clone, pack); err != nil {
		return request{}, err
	}
	if problem := checkSubject(req.Title); problem != "" {
		return request{}, refuse("title", "it %s", problem)
	}
	commits, err := checkCommits(quarantine, req, base)
	if err != nil {
		return request{}, err
	}
	main, err := readMain(clone, tip, base)
	if err != nil {
		return request{}, err
	}
	if err := checkBase(clone, base, tip, main); err != nil {
		return request{}, err
	}
	words, err := readWords(o.words)
	if err != nil {
		return request{}, err
	}
	footer, err := checkChanges(quarantine, commits, main, words)
	if err != nil {
		return request{}, err
	}
	bare := make([]string, len(words))
	for i, word := range words {
		bare[i] = shown(word)
	}
	if hasWord(shown(req.Body), bare) {
		return request{}, refuse("words", "the body contains a private word")
	}
	for _, text := range []struct{ name, text string }{{"task", req.Task}, {"title", req.Title}, {"body", req.Body}} {
		if hasWord(text.text, words) {
			return request{}, refuse("words", "the %s contains a private word", text.name)
		}
	}
	for _, c := range commits {
		if hasWord(c.message, words) {
			return request{}, refuse("words", "the message of %s contains a private word", c.hash)
		}
	}
	if problem := checkBody(req.Body); problem != "" {
		return request{}, refuse("text", "the PR text %s", problem)
	}
	if ctx.Err() != nil {
		return request{}, clone.refuse("time", "")
	}
	req.Body += footer
	return req, nil
}

// checkBase keeps old protected files, such as workflows, from going out with an old base.
func checkBase(clone repo, base, tip string, main mainFiles) error {
	list, err := listChanges(clone, commit{hash: tip, parent: base})
	if err != nil {
		return err
	}
	for _, c := range list {
		if !c.folder() && isProtected(c.path, true, main.protected) {
			return refuse("base", "protected files of main have changed since the branch started; it must start at a newer main")
		}
	}
	return nil
}

func readMain(clone repo, tip, base string) (main mainFiles, err error) {
	list, err := clone.run(nil, "cat-file", "blob", tip+":.github/agent-protected")
	if err != nil {
		return main, clone.refuse("paths", "main has no .github/agent-protected")
	}
	if main.protected, err = parseProtected(string(list)); err != nil {
		return main, refuse("paths", ".github/agent-protected on main is empty or has a line that is not understood")
	}
	if main.now, err = listTree(clone, tip); err != nil {
		return main, err
	}
	main.base, err = listTree(clone, base)
	return main, err
}
