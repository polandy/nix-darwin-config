package main

import (
	"context"
	"os"
	"strings"
	"syscall"
	"time"
)

// publisher has the key and the network; it never sees the request file, only what the checks let through.
type publisher struct {
	ledger                                 ledger
	app                                    app
	projects, quarantine, git, gitURL, off string
	now                                    func() time.Time
}

// push publishes the commit as agent/<task>. After any refusal it can be run again.
func (p publisher) push(ctx context.Context, req request) error {
	if err := checkOff(p.off); err != nil {
		return err
	}
	name, err := checkProject(p.projects, req.Project)
	if err != nil {
		return err
	}
	if err := checkTask(req.Task); err != nil {
		return err
	}
	// An empty one would delete the branch.
	if !commitHash.MatchString(req.Commit) {
		return refuse("branch", "the commit is not a hash")
	}
	// One push at a time, or the state could miss where the branch is. Every push has the key file, so that is the lock.
	lock, err := os.Open(p.app.key)
	if err != nil {
		return refuse("key", "it cannot be opened")
	}
	defer lock.Close()
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return refuse("push", "another one is running")
	}
	if err := p.ledger.attempt(req.Project, req.Task, p.now()); err != nil {
		return err
	}
	gh, err := p.app.connect(ctx, name, p.now())
	if err != nil {
		return err
	}
	return p.pushBranch(ctx, gh, req)
}

func (p publisher) pushBranch(ctx context.Context, gh github, req request) error {
	git := repo{ctx: ctx, git: p.git, dir: p.quarantine}
	key, url, ref := req.Project+"/"+req.Task, p.gitURL+"/"+gh.repo+".git", "refs/heads/agent/"+req.Task
	out, err := git.online(p.gitURL, gh.token, "ls-remote", url, ref)
	there, _, _ := strings.Cut(string(out), "\t")
	if err != nil || len(out) != 0 && string(out) != there+"\t"+ref+"\n" {
		return git.refuse("github", "it cannot be asked for the branch")
	}
	known, err := p.ledger.branch(key, nil)
	if err != nil {
		return err
	}
	// Next counts too: a crash after the push leaves it unconfirmed.
	if there != known.Last && (known.Next == "" || there != known.Next) {
		return refuse("branch", "on GitHub it is not where the door left it")
	}
	if there != req.Commit {
		if _, err := p.ledger.branch(key, &branch{Last: there, Next: req.Commit}); err != nil {
			return err
		}
		if err := checkOff(p.off); err != nil {
			return err
		}
		// An empty lease means that the branch must not exist.
		if _, err := git.online(p.gitURL, gh.token, "push", "--quiet", "--force-with-lease="+ref+":"+there, url, req.Commit+":"+ref); err != nil {
			return git.refuse("github", "the push failed, or its answer was lost")
		}
	}
	_, err = p.ledger.branch(key, &branch{Last: req.Commit})
	return err
}
