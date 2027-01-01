package main

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

const (
	maxPacks   = 20 // In a clone: every fetch with something new adds one.
	halfBundle = "main-*.half"
)

// mains brings each project's main up to date for the judge, also without a request. It comes after the requests and logs only what fails: the next run does it again.
func (r *runner) mains(ctx context.Context) {
	files, _ := os.ReadDir(r.ledger.dir)
	for _, file := range files { // Of a killed run.
		if half, _ := filepath.Match(halfBundle, file.Name()); half && os.Remove(filepath.Join(r.ledger.dir, file.Name())) != nil {
			r.stuck++
		}
	}
	projects := map[string]string{}
	data, err := os.ReadFile(r.projects)
	if err != nil || json.Unmarshal(data, &projects) != nil {
		r.write(logLine{Result: "main", Rule: "project"})
	}
	clone := func(project string) string { return filepath.Join(r.clones, project+".git") }
	looked := map[string]time.Time{} // Every fetch, a failed one too, begins with git init, which writes there.
	for project := range projects {
		if info, err := os.Lstat(clone(project)); err == nil {
			looked[project] = info.ModTime()
		}
	}
	list := slices.Sorted(maps.Keys(projects))
	slices.SortStableFunc(list, func(a, b string) int { return looked[a].Compare(looked[b]) })
	for _, project := range list {
		if !r.ready(ctx) {
			if checkOff(r.off) == nil {
				r.write(logLine{Result: "main", Rule: "skipped"})
			}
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
	path, head := filepath.Join(r.bundles, project+".bundle"), "# v2 git bundle\n"+strings.TrimSpace(string(tip))+" refs/heads/main\n\n"
	if err == nil && !startsWith(path, head) {
		err = r.bundle(clone, path, head)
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

// bundle makes the file in the state folder, which the check cannot reach. Git gets it open and knows no path there.
func (r *runner) bundle(clone repo, path, head string) error {
	half, err := os.CreateTemp(r.ledger.dir, halfBundle) // With O_EXCL: it follows no link.
	if err != nil {
		return err
	}
	defer os.Remove(half.Name()) // When it got no other name.
	defer half.Close()
	clone.to = half
	if _, err := clone.run(nil, "bundle", "create", "--quiet", "--version=2", "-", "refs/heads/main"); err != nil {
		return err
	}
	if !hasStart(half, head) {
		return errors.New("main has moved, or it is no bundle")
	}
	return show(half, path)
}

func startsWith(path, text string) bool {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer file.Close()
	if info, err := file.Stat(); err != nil || !info.Mode().IsRegular() {
		return false
	}
	return hasStart(file, text)
}

func hasStart(file *os.File, text string) bool {
	start := make([]byte, len(text))
	_, err := file.ReadAt(start, 0)
	return err == nil && string(start) == text
}

// show gives a complete file its name, readable for the folder's group.
func show(half *os.File, path string) error {
	if err := errors.Join(half.Chmod(0o640), half.Sync()); err != nil {
		return err
	}
	if err := os.Rename(half.Name(), path); err != nil {
		return err
	}
	return syncFolder(filepath.Dir(path))
}
