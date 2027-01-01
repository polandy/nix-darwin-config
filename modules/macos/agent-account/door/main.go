// agent-door: checks what a sandboxed agent wants to publish, see docs/dev/agent-tasks.md.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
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
	git, off                     string
}

// These flags must be given: an absolute path, an address that the caller of run allows, an ID that GitHub gave the App.
type (
	pathFlag    string
	addressFlag string
	idFlag      string
	pathsFlag   []string // May be given more than once, or not at all.
	commandFlag []string // One word each time; the first is a path.
)

func (p *pathFlag) String() string           { return string(*p) }
func (p *pathFlag) Set(text string) error    { *p = pathFlag(text); return nil }
func (a *addressFlag) String() string        { return string(*a) }
func (a *addressFlag) Set(text string) error { *a = addressFlag(text); return nil }

func (i *idFlag) String() string        { return string(*i) }
func (i *idFlag) Set(text string) error { *i = idFlag(text); return nil }

func (p *pathsFlag) String() string { return "" }
func (p *pathsFlag) Set(text string) error {
	if !filepath.IsAbs(text) {
		return errors.New("not an absolute path")
	}
	*p = append(*p, text)
	return nil
}

func (c *commandFlag) String() string        { return "" }
func (c *commandFlag) Set(text string) error { *c = append(*c, text); return nil }

// action is a command after its flags are read; it returns what to print.
type action func(ctx context.Context, argument string) (string, error)

var (
	https = regexp.MustCompile(`^https://[a-z0-9.-]+(/[A-Za-z0-9._-]+)*$`)
	appID = regexp.MustCompile(`^[A-Za-z0-9.]+$`)
)

const defaultGrace = 10 * time.Second

// wholeLimit is that of the command; run has several requests, each with its own.
func wholeLimit(command string, each time.Duration) time.Duration {
	if command == "run" {
		return 5 * each
	}
	return each
}

// shares splits the grace: for the command to end, and for each of two outputs that nobody may read.
func shares(grace time.Duration) (command, output time.Duration) { return grace * 3 / 4, grace / 8 }

func main() { os.Exit(run(os.Args[1:], os.Stdin, os.Stdout, https)) }

// run prints a refusal or the command's result, and returns the exit code.
func run(args []string, in io.Reader, out io.Writer, allowed *regexp.Regexp) int {
	command := append(args[:len(args):len(args)], "")[0] // Capped: append must not write into the caller's array.
	flags := flag.NewFlagSet("agent-door "+command, flag.ContinueOnError)
	timeout := flags.Duration("timeout", 2*time.Minute, "limit for the whole command; for run, for each request")
	grace := flags.Duration("grace", defaultGrace, "how long after its limit or a signal the command may take to end")
	var do action
	arguments := 0
	switch command {
	case "setup":
		do = setupCommand(flags)
	case "fetch":
		do, arguments = fetchCommand(flags), 1
	case "check":
		do, arguments = checkCommand(flags), 1
	case "push":
		do = pushCommand(flags, in)
	case "run":
		do = runCommand(flags, timeout, grace)
	default:
		fmt.Fprintln(os.Stderr, "agent-door: needs a command: setup, fetch <project>, check <request file>, push or run")
		return 2
	}
	if flags.Parse(args[1:]) != nil {
		return 2
	}
	valid := flags.NArg() == arguments && (command != "check" || filepath.IsAbs(flags.Arg(0)))
	flags.VisitAll(func(f *flag.Flag) {
		switch value := f.Value.(type) {
		case *pathFlag:
			valid = valid && filepath.IsAbs(string(*value))
		case *addressFlag:
			valid = valid && allowed.MatchString(string(*value))
		case *idFlag:
			valid = valid && appID.MatchString(string(*value))
		case *commandFlag:
			valid = valid && len(*value) > 0 && filepath.IsAbs((*value)[0])
		}
	})
	if !valid {
		fmt.Fprintf(os.Stderr, "agent-door %s: needs %d arguments, absolute paths and https addresses\n", command, arguments)
		return 2
	}
	ctx, cancel := context.WithTimeout(context.Background(), wholeLimit(command, *timeout))
	defer cancel()
	// Git, or the child of run, is in another process group, so a signal to the door's does not reach it.
	ctx, stop := signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT)
	defer stop()
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE) // A closed output is an error then, not the end.
	ending, output := shares(*grace)
	result, err := finish(ctx, ending, func() (string, error) { return do(ctx, flags.Arg(0)) })
	code := 0
	if err != nil {
		result, code = err.Error()+"\n", 1
	}
	if put(output, out, result) != nil {
		put(output, os.Stderr, "agent-door "+command+": the result cannot be written\n")
		return 1
	}
	return code
}

// finish waits for do, but after the end of ctx only for the grace. What hangs then, a file that the check has left for example, ends with the process, and so do its locks.
func finish(ctx context.Context, grace time.Duration, do func() (string, error)) (result string, err error) {
	done := make(chan struct{})
	var late string // Not result and err: what hangs could still write them.
	var lateErr error
	go func() {
		late, lateErr = do()
		close(done)
	}()
	select {
	case <-done:
		return late, lateErr
	case <-ctx.Done():
	}
	select {
	case <-done:
		return late, lateErr
	case <-time.After(grace):
		return "", refuse("time", tooLong)
	}
}

// put waits only so long: what hangs elsewhere must not get more time because nobody reads this.
func put(limit time.Duration, out io.Writer, text string) error {
	over, stop := context.WithCancel(context.Background())
	stop()
	_, err := finish(over, limit, func() (string, error) { _, err := io.WriteString(out, text); return "", err })
	return err
}

func setupCommand(flags *flag.FlagSet) action {
	var l ledger
	flags.Var((*pathFlag)(&l.dir), "state", "folder to make for the door's state; must not exist")
	return func(context.Context, string) (string, error) { return "made\n", l.create() }
}

// checkCommand has no flag for a key or an address, and nothing behind it opens a connection.
func checkCommand(flags *flag.FlagSet) action {
	var o options
	flags.UintVar(&o.owner, "owner", 0, "uid that must own the request file")
	flags.Var((*pathFlag)(&o.projects), "projects", "JSON file, project to GitHub repository")
	flags.Var((*pathFlag)(&o.clones), "clones", "directory with the door's bare clone of each project, <project>.git")
	flags.Var((*pathFlag)(&o.quarantine), "quarantine", "bare repository to make for the request; must not exist, stays for the caller")
	flags.Var((*pathsFlag)(&o.words), "words", "file with private words, one per line; may be given more than once")
	flags.Var((*pathFlag)(&o.git), "git", "git's path")
	flags.Var((*pathFlag)(&o.off), "off", "file that switches the door off when it exists")
	return func(ctx context.Context, file string) (string, error) {
		req, err := check(ctx, o, file)
		if err != nil {
			return "", err
		}
		line, _ := json.Marshal(result{req, o.quarantine}) // Cannot fail: strings.
		return "passes\n" + string(line) + "\n", nil
	}
}

// check applies the rules in their order; the first one broken refuses the request. It returns what may be published.
func check(ctx context.Context, o options, file string) (request, error) {
	if err := checkOff(o.off); err != nil {
		return request{}, err
	}
	data, err := readRequest(file, o.owner)
	if err != nil {
		return request{}, err
	}
	req, bundle, err := parseRequest(data)
	if err != nil {
		return request{}, err
	}
	if _, err := checkProject(o.projects, req.Project); err != nil {
		return request{}, err
	}
	if err := checkTask(req.Task); err != nil {
		return request{}, err
	}
	base, pack, err := parseBundle(bundle, req)
	if err != nil {
		return request{}, err
	}
	clone := repo{ctx: ctx, git: o.git, dir: filepath.Join(o.clones, req.Project+".git"), shared: true}
	// Once, so that every rule sees the same main.
	out, err := clone.run(nil, "rev-parse", "--verify", "refs/heads/main^{commit}")
	if err != nil {
		return request{}, clone.refuse("project", "the door's clone has no main")
	}
	tip := strings.TrimSpace(string(out))
	if _, err := clone.run(nil, "merge-base", "--is-ancestor", base, tip); err != nil {
		return request{}, clone.refuse("bundle", "its prerequisite is not a commit of main")
	}
	quarantine := repo{ctx: ctx, git: o.git, dir: o.quarantine, shared: true}
	if err := quarantine.unpack(clone, pack, maxRequest); err != nil {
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
