package main

import (
	"context"
	"flag"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

var refusedLine = regexp.MustCompile(`^refused: (off|file|project|task|bundle|pack|title|commits|base|paths|size|words|text|time): ([ -~]{1,1000})\n$`)

// runner works through the spool folder once.
type runner struct {
	*publisher
	fetcher       fetcher
	owner         uint
	words, child  []string // child starts the door's program, in a sandbox.
	in, out, work string
	bundles       string        // Main of each project, for the judge.
	packs         int           // So many in a clone are not joined yet.
	limit         time.Duration // For each request.
	grace         time.Duration
	log           io.Writer
	mute          bool // The log takes no more.
	stuck         int  // Entries that can be neither moved nor removed.
}

func runCommand(flags *flag.FlagSet, limit, grace *time.Duration) action {
	r := runner{publisher: publisherFlags(flags), log: os.Stderr}
	flags.UintVar(&r.owner, "owner", 0, "uid that must own the request files")
	flags.Uint64Var(&r.fetcher.most, "max-bytes", maxFetch, "size of what one fetch may bring")
	flags.Var((*pathsFlag)(&r.words), "words", "file with private words, one per line; may be given more than once")
	flags.Var((*commandFlag)(&r.child), "child", "command that starts the check in its sandbox, one word each time")
	flags.Var((*pathFlag)(&r.work), "work", "the door's own folder, on the same volume as -in")
	flags.Var((*pathFlag)(&r.in), "in", "folder where requests arrive")
	flags.Var((*pathFlag)(&r.out), "out", "folder for the answers")
	flags.Var((*pathFlag)(&r.bundles), "main", "folder for a bundle of each project's main, on the same volume as -state")
	flags.IntVar(&r.packs, "packs", maxPacks, "so many packs in a clone are not joined yet")
	return func(ctx context.Context, _ string) (string, error) {
		self, err := os.Executable()
		if err != nil {
			return "", refuse("run", "the door's program cannot be found")
		}
		r.child, r.limit, r.grace = append(r.child, self), *limit, *grace
		r.fetcher.projects, r.fetcher.clones, r.fetcher.git, r.fetcher.gitURL, r.fetcher.off = r.projects, r.clones, r.git, r.gitURL, r.off
		return "", r.run(ctx)
	}
}

// try fetches main, checks the request in a child and publishes the result. The quarantine goes into dir.
func (r *runner) try(ctx context.Context, file, dir string, line *logLine) (number int, err error) {
	data, err := readRequest(file, r.owner)
	if err != nil {
		return 0, err
	}
	req, _, err := parseRequest(data)
	if err != nil {
		return 0, err
	}
	if err := r.fetcher.fetch(ctx, req.Project); err != nil {
		return 0, err
	}
	line.Project = req.Project
	res, err := r.check(ctx, file, req, filepath.Join(dir, "quarantine"))
	if err != nil {
		return 0, err
	}
	line.Task, line.Commit = res.Task, res.Commit
	return r.push(ctx, res)
}

// check runs the checks in a process that hears nothing of key, App and state.
func (r *runner) check(ctx context.Context, file string, req request, quarantine string) (result, error) {
	args := append(slices.Clone(r.child), "check", "-owner", strconv.FormatUint(uint64(r.owner), 10), "-timeout", r.limit.String(),
		"-projects", r.projects, "-clones", r.clones, "-quarantine", quarantine, "-git", r.git, "-off", r.off)
	for _, words := range r.words {
		args = append(args, "-words", words)
	}
	cmd := exec.CommandContext(ctx, args[0], append(args[1:], file)...)
	cmd.Dir, cmd.Env = "/", []string{} // Nil would be the door's own environment.
	endTogether(cmd)
	out := capped{most: maxResult}
	cmd.Stdout = &out
	err := cmd.Run()
	if cmd.Process != nil {
		syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) // What it left running.
	}
	if ctx.Err() != nil {
		return result{}, refuse("time", tooLong)
	}
	if why := refusedLine.FindStringSubmatch(out.data.String()); why != nil {
		return result{}, refusal{why[1], why[2]}
	}
	res, resultErr := readResult(&out.data)
	same := strings.HasPrefix(res.Body, req.Body)
	req.Body = res.Body // With the footer.
	if err != nil || resultErr != nil || !same || res.request != req || res.Quarantine != quarantine ||
		checkTask(res.Task) != nil || !commitHash.MatchString(res.Commit) {
		return result{}, refuse("check", "it did not end as it should, or the request has changed meanwhile")
	}
	return res, nil
}
