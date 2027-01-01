package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// publisher has the key and the network; it never sees the request file, only what the checks let through.
type publisher struct {
	ledger                             ledger
	app                                app
	projects, clones, git, gitURL, off string
	now                                func() time.Time
}

// pushCommand has no flag for the request or the quarantine: both come from the result of the check, on standard input.
func pushCommand(flags *flag.FlagSet, in io.Reader) action {
	p := publisherFlags(flags)
	return func(ctx context.Context, _ string) (string, error) {
		res, err := readResult(in)
		if err != nil {
			return "", err
		}
		number, err := p.push(ctx, res)
		return fmt.Sprintf("PR %d\n", number), err
	}
}

func publisherFlags(flags *flag.FlagSet) *publisher {
	p := &publisher{app: app{owner: os.Getuid()}, now: time.Now}
	flags.Var((*pathFlag)(&p.projects), "projects", "JSON file, project to GitHub repository")
	flags.Var((*pathFlag)(&p.clones), "clones", "directory with the door's bare clone of each project, <project>.git")
	flags.Var((*pathFlag)(&p.git), "git", "git's path")
	flags.Var((*pathFlag)(&p.off), "off", "file that switches the door off when it exists")
	flags.Var((*pathFlag)(&p.app.key), "key", "the App's key, mode 600 or 400")
	flags.Var((*idFlag)(&p.app.id), "app", "the App's client ID")
	flags.Var((*idFlag)(&p.app.installation), "installation", "number of the App's installation")
	flags.Var((*addressFlag)(&p.app.api), "api", "GitHub's address for its API")
	flags.Var((*addressFlag)(&p.gitURL), "git-url", "GitHub's address for git")
	flags.Var((*pathFlag)(&p.ledger.dir), "state", "folder that setup made")
	flags.IntVar(&p.ledger.perTask, "per-task", 12, "attempts for one task in 24 hours")
	flags.IntVar(&p.ledger.perDay, "per-day", 30, "attempts in 24 hours")
	flags.IntVar(&p.ledger.open, "open", 4, "tasks with an open PR")
	flags.DurationVar(&p.ledger.settle, "settle", 10*time.Minute, "how long after its last attempt a task keeps its place in any case")
	return p
}

// push publishes the commit as agent/<task> with its PR, and returns the PR's number. After any refusal it can be run again.
func (p publisher) push(ctx context.Context, res result) (number int, err error) {
	if err := checkOff(p.off); err != nil {
		return 0, err
	}
	name, err := checkProject(p.projects, res.Project)
	if err != nil {
		return 0, err
	}
	if err := checkTask(res.Task); err != nil {
		return 0, err
	}
	// An empty one would delete the branch.
	if !commitHash.MatchString(res.Commit) {
		return 0, refuse("branch", "the commit is not a hash")
	}
	// One push at a time, or the state could miss where the branch is. Every push has the key file, so that is the lock.
	key, err := os.Open(p.app.key)
	if err != nil {
		return 0, refuse("key", "it cannot be opened")
	}
	defer key.Close()
	free, err := lock(key, "push", "another one is running")
	if err != nil {
		return 0, err
	}
	defer free(&err)
	// Is this the state folder at all? Only then is something removed there.
	if _, err := p.ledger.branch(res.Project+"/"+res.Task, nil); err != nil {
		return 0, err
	}
	git := repo{ctx: ctx, git: p.git, dir: filepath.Join(p.ledger.dir, "push")}
	if os.RemoveAll(git.dir) != nil { // Of a killed push.
		return 0, refuse("state", "the repository of an earlier push cannot be removed")
	}
	defer os.RemoveAll(git.dir)
	pack, err := readPack(res.Quarantine)
	if err != nil {
		return 0, refuse("result", "its quarantine is gone or does not have the commit")
	}
	if err := git.unpack(repo{dir: filepath.Join(p.clones, res.Project+".git")}, pack, maxPack); err != nil {
		return 0, err
	}
	if _, err := git.run(nil, "cat-file", "-e", res.Commit+"^{commit}"); err != nil {
		return 0, git.refuse("result", "its quarantine is gone or does not have the commit")
	}
	if err := p.ledger.attempt(res.Project, res.Task, p.now()); err != nil {
		return 0, err
	}
	gh, err := p.app.connect(ctx, name, p.now())
	if err != nil {
		return 0, err
	}
	pulls, err := gh.pulls(ctx, res.Task)
	if err != nil {
		return 0, err
	}
	if slices.ContainsFunc(pulls, pull.closed) {
		if !slices.ContainsFunc(pulls, pull.open) {
			if err := p.ledger.closed(res.Project, res.Task); err != nil {
				return 0, err
			}
		}
		return 0, errClosed
	}
	if len(pulls) > 1 || len(pulls) == 1 && pulls[0].Base.Ref != "main" {
		return 0, refuse("pr", "there is one into another branch than main")
	}
	if err := p.ledger.take(res.Project+"/"+res.Task, p.now(), func(key string) bool { return p.hasNoOpenPull(ctx, key) }); err != nil {
		if ctx.Err() != nil { // GitHub was not asked about all of them, so the next try asks again.
			p.ledger.update(func(s *state) error { s.Full = 0; return nil })
			return 0, refuse("time", tooLong)
		}
		return 0, err
	}
	if err := p.pushBranch(gh, git, res.request); err != nil {
		return 0, err
	}
	if err := checkOff(p.off); err != nil {
		return 0, err
	}
	text := map[string]string{"title": res.Title, "body": res.Body}
	if len(pulls) == 1 {
		return gh.writePull(ctx, pulls[0].Number, res.Task, text)
	}
	text["head"], text["base"] = "agent/"+res.Task, "main"
	return gh.writePull(ctx, 0, res.Task, text)
}

// hasNoOpenPull asks GitHub about another task, with a token for that one's repository. Without a clear answer it is false.
func (p publisher) hasNoOpenPull(ctx context.Context, key string) bool {
	project, task, _ := strings.Cut(key, "/")
	name, err := checkProject(p.projects, project)
	if err != nil {
		return false
	}
	gh, err := p.app.connect(ctx, name, p.now())
	if err != nil {
		return false
	}
	pulls, err := gh.pulls(ctx, task)
	return err == nil && !slices.ContainsFunc(pulls, pull.open)
}

func (p publisher) pushBranch(gh github, git repo, req request) error {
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
