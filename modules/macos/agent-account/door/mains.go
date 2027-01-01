package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

const maxPacks = 20 // In a clone: every fetch with something new adds one.

// mains brings each project's main up to date for the judge, also without a request. It comes after the requests and logs only what fails: the next run does it again.
func (r *runner) mains(ctx context.Context) {
	projects := map[string]string{}
	data, err := os.ReadFile(r.projects)
	if err != nil || json.Unmarshal(data, &projects) != nil {
		r.write(logLine{Result: "main", Rule: "project"})
	}
	for _, project := range slices.Sorted(maps.Keys(projects)) {
		if !r.ready(ctx) {
			return
		}
		if why := (refusal{}); errors.As(r.main(ctx, project), &why) {
			r.write(logLine{Result: "main", Rule: why.rule, Project: project})
		}
	}
}

func (r *runner) main(ctx context.Context, project string) error {
	ctx, cancel := context.WithTimeout(ctx, r.limit)
	defer cancel()
	if err := r.fetcher.fetch(ctx, project); err != nil {
		return err
	}
	clone := repo{ctx: ctx, git: r.git, dir: filepath.Join(r.clones, project+".git")}
	tip, err := clone.run(nil, "rev-parse", "--verify", "refs/heads/main^{commit}")
	path, half := filepath.Join(r.bundles, project+".bundle"), filepath.Join(r.bundles, "."+project+".bundle")
	if err == nil && !startsWith(path, "# v2 git bundle\n"+strings.TrimSpace(string(tip))+" refs/heads/main\n\n") {
		if _, err = clone.run(nil, "bundle", "create", "--quiet", "--version=2", half, "refs/heads/main"); err == nil {
			err = show(half, path)
		}
	}
	if err != nil {
		return clone.refuse("bundle", "main cannot be written")
	}
	files, err := os.ReadDir(filepath.Join(clone.dir, "objects", "pack"))
	packs := slices.DeleteFunc(files, func(file os.DirEntry) bool { return !strings.HasSuffix(file.Name(), ".pack") })
	if err == nil && len(packs) > r.packs {
		_, err = clone.run(nil, "repack", "-a", "-d", "--quiet", "--no-write-bitmap-index")
	}
	if err != nil {
		return clone.refuse("repack", "the clone's packs cannot be joined")
	}
	return nil
}

func startsWith(path, text string) bool {
	file, err := os.Open(path)
	if err != nil {
		return false
	}
	defer file.Close()
	start := make([]byte, len(text))
	_, err = io.ReadFull(file, start)
	return err == nil && bytes.Equal(start, []byte(text))
}

// show gives a complete file its name, readable for the folder's group.
func show(half, path string) error {
	file, err := os.Open(half)
	if err != nil {
		return err
	}
	if err := errors.Join(file.Chmod(0o640), file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := os.Rename(half, path); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(path))
}
