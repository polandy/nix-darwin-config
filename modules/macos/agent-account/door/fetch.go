package main

import (
	"context"
	"errors"
	"flag"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const maxFetch = 1 << 30

type fetcher struct {
	projects, clones, git, gitURL, off string
	most                               uint64
}

func fetchCommand(flags *flag.FlagSet) action {
	var f fetcher
	flags.Var((*pathFlag)(&f.projects), "projects", "JSON file, project to GitHub repository")
	flags.Var((*pathFlag)(&f.clones), "clones", "directory with the door's bare clone of each project, <project>.git")
	flags.Var((*pathFlag)(&f.git), "git", "git's path")
	flags.Var((*addressFlag)(&f.gitURL), "git-url", "GitHub's address for git")
	flags.Var((*pathFlag)(&f.off), "off", "file that switches the door off when it exists")
	flags.Uint64Var(&f.most, "max-bytes", maxFetch, "size of what one fetch may bring")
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
	pack := filepath.Join(clone.dir, "objects", "pack")
	for _, dir := range []string{clone.dir, filepath.Dir(pack), pack} {
		if info, err := os.Lstat(dir); err == nil && !info.IsDir() || err != nil && !errors.Is(err, fs.ErrNotExist) {
			return refuse("fetch", "the clone has something else in place of a folder")
		}
	}
	if _, err := clone.run(nil, "init", "--quiet", "--bare", "--object-format=sha1", "--template="); err != nil {
		return clone.refuse("fetch", "the clone cannot be made")
	}
	files, err := os.ReadDir(pack)
	if err != nil {
		return refuse("fetch", "the clone cannot be read")
	}
	for _, file := range files {
		// What an interrupted fetch or repack left.
		if name := file.Name(); (strings.HasPrefix(name, "tmp_") || strings.HasPrefix(name, ".tmp-")) && os.Remove(filepath.Join(pack, name)) != nil {
			return refuse("fetch", "the rest of an earlier one cannot be removed")
		}
	}
	free, err := limitFiles(f.most)
	if err != nil {
		return refuse("fetch", "its size cannot be limited")
	}
	defer free()
	// No "+": a main that was rewritten is refused.
	if _, err := clone.online(f.gitURL, "", "-c", "fetch.unpackLimit=1", "fetch", "--quiet", "--no-tags", "--no-auto-maintenance", "--no-write-fetch-head", f.gitURL+"/"+name+".git", "refs/heads/main:refs/heads/main"); err != nil {
		return clone.refuse("fetch", "main cannot be fetched, is too big, or was rewritten")
	}
	return nil
}

// limitFiles limits the size of a file for this process and those it starts; git has no such option for a fetch. Unpack limit 1 makes git write one file.
func limitFiles(most uint64) (free func(), err error) {
	var before syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_FSIZE, &before); err != nil {
		return nil, err
	}
	limit := syscall.Rlimit{Cur: min(most, before.Cur), Max: before.Max}
	return func() { syscall.Setrlimit(syscall.RLIMIT_FSIZE, &before) }, syscall.Setrlimit(syscall.RLIMIT_FSIZE, &limit)
}
