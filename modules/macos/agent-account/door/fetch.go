package main

import (
	"context"
	"flag"
	"path/filepath"
)

type fetcher struct{ projects, clones, git, gitURL, off string }

func fetchCommand(flags *flag.FlagSet) action {
	var f fetcher
	flags.Var((*pathFlag)(&f.projects), "projects", "JSON file, project to GitHub repository")
	flags.Var((*pathFlag)(&f.clones), "clones", "directory with the door's bare clone of each project, <project>.git")
	flags.Var((*pathFlag)(&f.git), "git", "git's path")
	flags.Var((*addressFlag)(&f.gitURL), "git-url", "GitHub's address for git")
	flags.Var((*pathFlag)(&f.off), "off", "file that switches the door off when it exists")
	return func(ctx context.Context, project string) (string, error) { return "fetched\n", f.fetch(ctx, project) }
}

// fetch brings the door's clone to GitHub's main, and makes the clone if there is none. It has no token: the projects are public.
func (f fetcher) fetch(ctx context.Context, project string) error {
	if err := checkOff(f.off); err != nil {
		return err
	}
	name, err := checkProject(f.projects, project)
	if err != nil {
		return err
	}
	clone := repo{ctx: ctx, git: f.git, dir: filepath.Join(f.clones, project+".git")}
	if _, err := clone.run(nil, "init", "--quiet", "--bare", "--object-format=sha1", "--template="); err != nil {
		return clone.refuse("fetch", "the clone cannot be made")
	}
	// No "+": a main that was rewritten is refused.
	if _, err := clone.online(f.gitURL, "", "fetch", "--quiet", "--no-tags", "--no-auto-maintenance", "--no-write-fetch-head", f.gitURL+"/"+name+".git", "refs/heads/main:refs/heads/main"); err != nil {
		return clone.refuse("fetch", "main cannot be fetched, or was rewritten")
	}
	return nil
}
