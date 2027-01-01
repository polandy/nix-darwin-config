package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	maxTries = 3
	removers = 16               // At a time: each can need a thread, and too many end the program.
	writing  = 10 * time.Minute // For a file under a dot name, before it counts as left behind.
)

var (
	dropped = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,63})\.req$`)
	kept    = regexp.MustCompile(`^([0-9]{19})\.([0-9])\.([a-z0-9][a-z0-9-]{0,63})$`)
)

// waiting is a request in the work folder. Its file is called <since>.<tries>.<id>, so that the names sort as a queue.
type waiting struct {
	since string // When it was moved there or last tried: its owner can change the file's own time.
	tries int
	id    string
}

// logLine has only values that passed their check.
type logLine struct {
	Time    string `json:"time"`
	Result  string `json:"result"`
	Rule    string `json:"rule,omitempty"`
	Project string `json:"project,omitempty"`
	Task    string `json:"task,omitempty"`
	Commit  string `json:"commit,omitempty"`
	PR      int    `json:"pr,omitempty"`
	Count   int    `json:"count,omitempty"`
}

// openFolder follows no link and does not wait for a pipe.
func openFolder(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDONLY|syscall.O_DIRECTORY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
}

func readFolder(path string) ([]fs.DirEntry, error) {
	folder, err := openFolder(path)
	var list []fs.DirEntry
	if err == nil {
		defer folder.Close()
		list, err = folder.ReadDir(-1)
	}
	if err != nil {
		return nil, refuse("run", "a folder of the spool cannot be read")
	}
	slices.SortFunc(list, func(a, b fs.DirEntry) int { return strings.Compare(a.Name(), b.Name()) })
	return list, nil
}

// ready says whether there is time for one more step of its own limit, and nobody has stopped the run or switched the door off.
func (r *runner) ready(ctx context.Context) bool {
	end, limited := ctx.Deadline()
	return ctx.Err() == nil && !(limited && time.Until(end) < r.limit) && checkOff(r.off) == nil
}

// run does nothing while another one is at work.
func (r *runner) run(ctx context.Context) (err error) {
	if err := checkOff(r.off); err != nil && err != errOff { // Else no run would ever do anything, and nobody would know.
		return err
	}
	// In the state folder, which the check cannot open: what is left of it could hold the lock.
	file, err := os.OpenFile(filepath.Join(r.ledger.dir, "run.lock"), os.O_RDWR|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o600)
	if err != nil {
		return refuse("run", "its lock cannot be opened")
	}
	defer file.Close()
	free, err := lock(file, "run", "another one is running")
	if err != nil {
		r.write(logLine{Result: "busy"})
		return nil
	}
	defer free(&err)
	// A try whose answer cannot be written would be lost.
	probe := filepath.Join(r.out, ".probe")
	if writeSynced(probe, []byte("x")) != nil || os.Remove(probe) != nil {
		return refuse("run", "the folder for the answers cannot be written")
	}
	list, junk, err := r.collect()
	for _, w := range list {
		if err != nil || !r.ready(ctx) { // The rest waits, and no try is counted.
			break
		}
		err = r.handle(ctx, w)
	}
	// Last, because each could take its time.
	for _, path := range junk {
		if err == nil && ctx.Err() == nil {
			r.remove(path)
		}
	}
	if err == nil {
		r.mains(ctx)
	}
	if r.stuck > 0 {
		r.write(logLine{Result: "stuck", Count: r.stuck})
	}
	return err
}

// collect removes what a killed run left, and moves the requests out of the spool folder. It returns them as a queue, and what else is to be removed there.
func (r *runner) collect() (list []waiting, junk []string, err error) {
	answers, err := readFolder(r.out)
	if err != nil {
		return nil, nil, err
	}
	bundles, err := readFolder(r.bundles)
	if err != nil {
		return nil, nil, err
	}
	old, err := readFolder(r.work)
	if err != nil {
		return nil, nil, err
	}
	arrived, err := readFolder(r.in)
	if err != nil {
		return nil, nil, err
	}
	var left []string
	known := map[string]bool{}
	for _, file := range bundles {
		if strings.HasPrefix(file.Name(), ".") {
			left = append(left, filepath.Join(r.bundles, file.Name()))
		}
	}
	for _, file := range answers {
		if strings.HasPrefix(file.Name(), ".") {
			left = append(left, filepath.Join(r.out, file.Name()))
		}
		known[strings.TrimSuffix(file.Name(), ".json")] = true
	}
	for _, file := range old {
		name := kept.FindStringSubmatch(file.Name())
		if strings.HasPrefix(file.Name(), "junk-") {
			junk = append(junk, filepath.Join(r.work, file.Name()))
			continue
		}
		if name == nil || known[name[3]] { // With an answer, only the removal was missing.
			left = append(left, filepath.Join(r.work, file.Name()))
			continue
		}
		tries, _ := strconv.Atoi(name[2])
		list = append(list, waiting{name[1], tries, name[3]})
		known[name[3]] = true
	}
	r.remove(left...)
	type arrival struct {
		path, id string
		time     time.Time
	}
	var fresh []arrival
	// Out of the way at once: until it is removed, a good request could come under the same name.
	discard := func(path, prefix string) string {
		to := prefix + "junk-" + r.stamp() + "." + strconv.Itoa(len(junk))
		if os.Rename(path, to) != nil {
			r.stuck++
			return ""
		}
		junk = append(junk, to)
		return to
	}
	for _, file := range arrived {
		path := filepath.Join(r.in, file.Name())
		info, err := file.Info()
		if errors.Is(err, fs.ErrNotExist) || err == nil && strings.HasPrefix(file.Name(), ".") && r.now().Sub(info.ModTime()).Abs() < writing {
			continue
		}
		if err != nil {
			r.stuck++
			continue
		}
		name := dropped.FindStringSubmatch(file.Name())
		if info.IsDir() { // One that is not the door's own can only get another name.
			path = discard(path, r.in+"/.")
			if info, err = os.Lstat(path); name == nil || err != nil || info.IsDir() {
				continue
			}
			junk = junk[:len(junk)-1] // A request has taken its place.
		} else if name == nil {
			discard(path, r.work+"/")
			continue
		}
		fresh = append(fresh, arrival{path, name[1], info.ModTime()})
	}
	slices.SortStableFunc(fresh, func(a, b arrival) int { return a.time.Compare(b.time) })
	for _, file := range fresh {
		if known[file.id] { // The answer under this name belongs to the first.
			r.write(logLine{Result: "refused", Rule: "id"})
			discard(file.path, r.work+"/")
			continue
		}
		w := waiting{r.stamp(), 0, file.id}
		if os.Rename(file.path, r.file(w)) != nil {
			r.stuck++
			continue
		}
		// Only now, when nobody can replace it. A run killed before this leaves it in the queue.
		if info, err := os.Lstat(r.file(w)); err == nil && !info.Mode().IsRegular() {
			discard(r.file(w), r.work+"/")
			continue
		}
		list = append(list, w)
	}
	return list, junk, nil
}

func (r *runner) stamp() string { return fmt.Sprintf("%019d", r.now().UnixNano()) }

func (r *runner) file(w waiting) string {
	return filepath.Join(r.work, w.since+"."+strconv.Itoa(w.tries)+"."+w.id)
}

// remove waits for all of them together, but not for long: who still writes there could hold it up for good.
func (r *runner) remove(paths ...string) {
	next, gone := make(chan string, len(paths)), make(chan bool, len(paths))
	for _, path := range paths {
		next <- path
	}
	close(next)
	for range min(removers, len(paths)) {
		go func() {
			for path := range next {
				gone <- os.RemoveAll(path) == nil
			}
		}()
	}
	limit := time.After(r.grace / 10)
	for i := range paths {
		select {
		case ok := <-gone:
			if !ok {
				r.stuck++
			}
		case <-limit:
			r.stuck += len(paths) - i
			return
		}
	}
}

// handle tries a request once and answers it, unless it is to wait for the next run. An error ends the run.
func (r *runner) handle(ctx context.Context, w waiting) error {
	if w.tries >= maxTries { // The last one was killed.
		return r.answer(w, logLine{Rule: "time"}, refuse("time", tooLong))
	}
	dir, err := os.MkdirTemp(r.work, "check-")
	if err != nil {
		return refuse("run", "the quarantine has no place")
	}
	defer func() { r.remove(dir) }() // After the answer.
	before := r.file(w)
	w.since, w.tries = r.stamp(), w.tries+1 // So the others come first next time.
	file := r.file(w)
	if os.Rename(before, file) != nil {
		r.stuck++
		return nil
	}
	if syncFolder(r.work) != nil {
		return refuse("run", "the try cannot be written down")
	}
	limited, cancel := context.WithTimeout(ctx, r.limit)
	defer cancel()
	var line, tried logLine // What hangs could still write to tried.
	ended, refused := finish(limited, r.grace/2, func() (_ string, err error) {
		tried.PR, err = r.try(limited, file, dir, &tried)
		return "ended", err
	})
	if ended != "" {
		line = tried
	}
	var why refusal
	errors.As(refused, &why)
	line.Rule = why.rule
	off := why.rule == "off" && checkOff(r.off) != nil // Not on the word of the check alone.
	if off && os.Rename(file, before) != nil {
		r.stuck++
	}
	if off || w.tries < maxTries && slices.Contains([]string{"fetch", "github", "token", "time", "off"}, why.rule) {
		line.Result = "waits"
		r.write(line)
	} else {
		err = r.answer(w, line, refused)
	}
	if ended == "" && err == nil {
		return refuse("run", "a request hangs, and may still have the locks")
	}
	return err
}

// answer writes the file before the log line, because the log may be stuck. The file appears as a whole.
func (r *runner) answer(w waiting, line logLine, refused error) error {
	content := map[string]any{"pr": line.PR}
	line.Result = "published"
	if refused != nil {
		content = map[string]any{"refused": refused.Error()}
		line.Result = "refused"
	}
	data, _ := json.Marshal(content) // Cannot fail: a number or a string.
	half := filepath.Join(r.out, "."+w.id+".json")
	if writeSynced(half, data) != nil || show(half, filepath.Join(r.out, w.id+".json")) != nil {
		return refuse("run", "the answer cannot be written")
	}
	r.write(line)
	r.remove(r.file(w))
	return nil
}

func (r *runner) write(line logLine) {
	if r.mute {
		return
	}
	line.Time = r.now().UTC().Format(time.RFC3339)
	data, _ := json.Marshal(line)
	r.mute = put(r.grace/10, r.log, string(data)+"\n") != nil
}
