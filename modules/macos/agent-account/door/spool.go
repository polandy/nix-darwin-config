package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	maxTries = 3
	writing  = 10 * time.Minute // For a file under a dot name, before it counts as left behind.
)

var (
	dropped = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,63})\.req$`)
	kept    = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,63})\.([0-9])$`)
)

type waiting struct {
	id      string
	tries   int
	arrived time.Time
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

// run does nothing while another one is at work.
func (r *runner) run(ctx context.Context) (err error) {
	work, err := os.Open(r.work)
	if err != nil {
		return refuse("run", "the work folder cannot be opened")
	}
	defer work.Close()
	free, err := lock(work, "run", "another one is running")
	if err != nil {
		return nil
	}
	defer free(&err)
	list, err := r.collect()
	for _, w := range list {
		// Switched off, stopped or out of time: the rest waits, and no try is counted.
		if err != nil || ctx.Err() != nil || r.late || checkOff(r.off) != nil {
			break
		}
		err = r.handle(ctx, w)
	}
	if r.stuck.Load() > 0 {
		r.write(logLine{Result: "stuck", Count: int(r.stuck.Load())})
	}
	return err
}

// collect removes what a killed run left, empties the spool folder, and returns the requests in the order of their arrival.
func (r *runner) collect() (list []waiting, err error) {
	known := map[string]bool{}
	answers, err := os.ReadDir(r.out)
	if err != nil {
		return nil, refuse("run", "the folder for the answers cannot be read")
	}
	for _, file := range answers {
		if strings.HasPrefix(file.Name(), ".") {
			r.remove(filepath.Join(r.out, file.Name()))
		} else if id, ok := strings.CutSuffix(file.Name(), ".json"); ok {
			known[id] = true
		}
	}
	old, err := os.ReadDir(r.work)
	if err != nil {
		return nil, refuse("run", "the work folder cannot be read")
	}
	for _, file := range old {
		name := kept.FindStringSubmatch(file.Name())
		info, err := file.Info()
		if name == nil || known[name[1]] || err != nil { // With an answer, only the removal was missing.
			r.remove(filepath.Join(r.work, file.Name()))
			continue
		}
		tries, _ := strconv.Atoi(name[2])
		list = append(list, waiting{name[1], tries, info.ModTime()})
	}
	for _, w := range list {
		known[w.id] = true
	}
	arrived, err := os.ReadDir(r.in)
	if err != nil {
		return nil, refuse("run", "the spool folder cannot be read")
	}
	for _, file := range arrived {
		path := filepath.Join(r.in, file.Name())
		info, err := os.Lstat(path)
		if errors.Is(err, os.ErrNotExist) || err == nil && strings.HasPrefix(file.Name(), ".") && r.now().Sub(info.ModTime()).Abs() < writing {
			continue
		}
		name := dropped.FindStringSubmatch(file.Name())
		if name == nil || err != nil || !info.Mode().IsRegular() {
			r.remove(path)
			continue
		}
		if known[name[1]] { // The answer under this name belongs to the first.
			r.write(logLine{Result: "refused", Rule: "id"})
			r.remove(path)
			continue
		}
		w := waiting{name[1], 0, info.ModTime()}
		if os.Rename(path, r.file(w)) != nil {
			r.stuck.Add(1)
			continue
		}
		list = append(list, w)
	}
	slices.SortFunc(list, func(a, b waiting) int {
		return cmp.Or(a.arrived.Compare(b.arrived), strings.Compare(a.id, b.id))
	})
	return list, nil
}

func (r *runner) file(w waiting) string {
	return filepath.Join(r.work, w.id+"."+strconv.Itoa(w.tries))
}

func (r *runner) remove(path string) {
	// Half the grace, so that the result comes first. Who still writes there could hold it up for good.
	over, stop := context.WithCancel(context.Background())
	stop()
	if _, err := finish(over, r.grace/2, func() (string, error) { return "", os.RemoveAll(path) }); err != nil {
		r.stuck.Add(1)
	}
}

// handle tries a request once and answers it, unless it is to wait for the next run.
func (r *runner) handle(ctx context.Context, w waiting) error {
	var line logLine
	refused := refuse("time", tooLong) // Its last try was killed.
	if w.tries < maxTries {
		before := r.file(w)
		w.tries++
		if os.Rename(before, r.file(w)) != nil {
			r.stuck.Add(1)
			return nil
		}
		if syncFolder(r.work) != nil {
			return refuse("run", "the try cannot be written down")
		}
		limited, cancel := context.WithTimeout(ctx, r.limit)
		defer cancel()
		var tried logLine // What hangs could still write to it.
		file := r.file(w)
		_, refused = finish(limited, r.grace, func() (_ string, err error) {
			tried.PR, err = r.try(limited, file, &tried)
			return "", err
		})
		var why refusal
		errors.As(refused, &why)
		if r.late = why.rule == "time"; !r.late {
			line = tried
		}
		line.Rule = why.rule
		if why.rule == "off" {
			if os.Rename(r.file(w), before) != nil {
				r.stuck.Add(1)
			}
		}
		if why.rule == "off" || w.tries < maxTries && slices.Contains([]string{"fetch", "github", "token", "time"}, why.rule) {
			line.Result = "waits"
			r.write(line)
			return nil
		}
	} else {
		line.Rule = "time"
	}
	line.Result = "published"
	if refused != nil {
		line.Result = "refused"
	}
	r.write(line)
	if err := r.answer(w.id, line.PR, refused); err != nil {
		return err
	}
	r.remove(r.file(w))
	return nil
}

// answer is readable for the folder's group, and appears as a whole.
func (r *runner) answer(id string, number int, refused error) error {
	content := map[string]any{"pr": number}
	if refused != nil {
		content = map[string]any{"refused": refused.Error()}
	}
	data, _ := json.Marshal(content) // Cannot fail: a number or a string.
	half := filepath.Join(r.out, "."+id+".json")
	err := writeSynced(half, data)
	if err == nil {
		err = os.Chmod(half, 0o640)
	}
	if err == nil {
		err = os.Rename(half, filepath.Join(r.out, id+".json"))
	}
	if err == nil {
		err = syncFolder(r.out)
	}
	if err != nil {
		return refuse("run", "the answer cannot be written")
	}
	return nil
}

func (r *runner) write(line logLine) {
	line.Time = r.now().UTC().Format(time.RFC3339)
	json.NewEncoder(r.log).Encode(line)
}
