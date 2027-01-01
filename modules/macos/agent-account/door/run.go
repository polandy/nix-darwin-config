package main

import (
	"context"
	"flag"
	"fmt"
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

var refusedLine = regexp.MustCompile(`^refused: ([a-z]{1,20}): ([ -~]{1,1000})\n$`)

// runner takes one request through all steps.
type runner struct {
	*publisher
	fetcher      fetcher
	owner        uint
	words, child []string // child starts the door's program, in a sandbox.
	work         string
	limit        time.Duration // The child's own, in case that the runner is killed.
	grace        time.Duration
	stderr       io.Writer
}

func runCommand(flags *flag.FlagSet, limit, grace *time.Duration) action {
	r := runner{publisher: publisherFlags(flags), stderr: os.Stderr}
	flags.UintVar(&r.owner, "owner", 0, "uid that must own the request file")
	flags.Uint64Var(&r.fetcher.most, "max-bytes", maxFetch, "size of what one fetch may bring")
	flags.Var((*pathsFlag)(&r.words), "words", "file with private words, one per line; may be given more than once")
	flags.Var((*commandFlag)(&r.child), "child", "command that starts the check in its sandbox, one word each time")
	flags.Var((*pathFlag)(&r.work), "work", "the door's own folder, for the quarantine")
	return func(ctx context.Context, file string) (string, error) {
		self, err := os.Executable()
		if err != nil {
			return "", refuse("run", "the door's program cannot be found")
		}
		r.child, r.limit, r.grace = append(r.child, self), *limit, *grace
		r.fetcher.projects, r.fetcher.clones, r.fetcher.git, r.fetcher.gitURL, r.fetcher.off = r.projects, r.clones, r.git, r.gitURL, r.off
		number, err := r.try(ctx, file)
		return fmt.Sprintf("PR %d\n", number), err
	}
}

// try fetches main, checks the request in a child and publishes the result.
func (r *runner) try(ctx context.Context, file string) (number int, err error) {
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
	dir, err := os.MkdirTemp(r.work, "check-")
	if err != nil {
		return 0, refuse("run", "the quarantine has no place")
	}
	defer func() {
		// Half the grace, so that the result comes first. Who still writes there could hold it up for good.
		over, stop := context.WithCancel(context.Background())
		stop()
		if _, err := finish(over, r.grace/2, func() (string, error) { return "", os.RemoveAll(dir) }); err != nil {
			fmt.Fprintln(r.stderr, "agent-door run: the quarantine cannot be removed")
		}
	}()
	res, err := r.check(ctx, file, req, filepath.Join(dir, "quarantine"))
	if err != nil {
		return 0, err
	}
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
	if err != nil || resultErr != nil || !same || res.request != req || res.Quarantine != quarantine {
		return result{}, refuse("check", "it did not end as it should, or the request has changed meanwhile")
	}
	return res, nil
}
