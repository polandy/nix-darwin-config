// agent-door: checks what a sandboxed agent wants to publish, see docs/dev/agent-tasks.md.
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"
)

// refusal is the only error that leaves the program: the rule, and where it was broken. It never holds text of the request.
type refusal struct{ rule, text string }

func (r refusal) Error() string { return "refused: " + r.rule + ": " + r.text }

func refuse(rule, format string, args ...any) error {
	return refusal{rule, fmt.Sprintf(format, args...)}
}

type options struct {
	owner                        uint
	projects, clones, quarantine string
	git, request                 string
	timeout                      time.Duration
}

func main() { os.Exit(run(os.Args[1:], os.Stdout)) }

// run prints one line, "passes" or a refusal, and returns the exit code.
func run(args []string, out io.Writer) int {
	var o options
	flags := flag.NewFlagSet("agent-door", flag.ContinueOnError)
	flags.UintVar(&o.owner, "owner", 0, "uid that must own the request file")
	flags.StringVar(&o.projects, "projects", "", "JSON file, project to GitHub repository")
	flags.StringVar(&o.clones, "clones", "", "directory with the door's bare clone of each project, <project>.git")
	flags.StringVar(&o.quarantine, "quarantine", "", "bare repository to make for the request; must not exist, stays for the caller")
	flags.StringVar(&o.git, "git", "", "absolute path of git")
	flags.DurationVar(&o.timeout, "timeout", 2*time.Minute, "limit for the whole request")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() != 1 || !filepath.IsAbs(o.git) || !filepath.IsAbs(o.clones) || !filepath.IsAbs(o.quarantine) {
		fmt.Fprintln(os.Stderr, "agent-door: needs one request file, and absolute paths for -git, -clones and -quarantine")
		return 2
	}
	o.request = flags.Arg(0)
	ctx, cancel := context.WithTimeout(context.Background(), o.timeout)
	defer cancel()
	if err := check(ctx, o); err != nil {
		fmt.Fprintln(out, err)
		return 1
	}
	fmt.Fprintln(out, "passes")
	return 0
}

// check applies the rules in their order; the first one broken refuses the request.
func check(ctx context.Context, o options) error {
	data, err := readRequest(o.request, o.owner)
	if err != nil {
		return err
	}
	req, bundle, err := parseRequest(data)
	if err != nil {
		return err
	}
	if err := checkProject(o.projects, req); err != nil {
		return err
	}
	base, pack, err := parseBundle(bundle, req)
	if err != nil {
		return err
	}
	clone := repo{ctx, o.git, filepath.Join(o.clones, req.Project+".git")}
	if _, err := clone.run(nil, "merge-base", "--is-ancestor", base, "refs/heads/main"); err != nil {
		return clone.refuse("bundle", "its prerequisite is not a commit of main")
	}
	quarantine := repo{ctx, o.git, o.quarantine}
	if err := quarantine.unpack(clone, pack); err != nil {
		return err
	}
	if err := checkTitle(req.Title); err != nil {
		return err
	}
	if err := checkCommits(quarantine, req, base); err != nil {
		return err
	}
	return refuse("paths", "this version of the door cannot check them yet")
}
