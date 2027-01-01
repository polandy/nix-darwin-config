package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"syscall"
	"time"
)

// ledger is what the door remembers of its attempts to push, in a folder of its own, and how many it allows.
type ledger struct {
	dir                   string
	perTask, perDay, open int
	settle                time.Duration // So long after its last attempt a task keeps its place.
}

var errOff = refuse("off", "the door is switched off")

type state struct {
	Attempts []attempt         `json:"attempts"`
	Open     []string          `json:"open"`
	Branches map[string]branch `json:"branches"`
	Full     int64             `json:"full"` // When all places were last found taken.
}

// branch is where the door left a task's branch, and the commit that it is about to push; empty means none.
type branch struct {
	Last string `json:"last"`
	Next string `json:"next"`
}

type attempt struct {
	Task string `json:"task"`
	Time int64  `json:"time"`
}

// checkOff refuses when the off file is there, and when that cannot be seen.
func checkOff(file string) error {
	if _, err := os.Lstat(file); err == nil {
		return errOff
	} else if folder, folderErr := os.Stat(filepath.Dir(file)); !errors.Is(err, fs.ErrNotExist) || folderErr != nil || !folder.IsDir() {
		return refuse("off", "it cannot be seen whether the door is switched off")
	}
	return nil
}

func (l ledger) file() string { return filepath.Join(l.dir, "state.json") }

// create is for the setup only: a door that made a missing state itself would forget its limits.
func (l ledger) create() error {
	if os.Mkdir(l.dir, 0o700) != nil {
		return refuse("state", "its folder exists or cannot be made")
	}
	return l.save(state{Attempts: []attempt{}, Open: []string{}, Branches: map[string]branch{}})
}

// attempt counts one push of the task, before GitHub is asked for anything. Attempts of the last 24 hours count, and those of a clock that was ahead.
func (l ledger) attempt(project, task string, now time.Time) error {
	key := project + "/" + task
	return l.update(func(s *state) error {
		s.Attempts = slices.DeleteFunc(s.Attempts, func(a attempt) bool { return now.Unix()-a.Time >= 24*60*60 })
		same := 0
		for _, a := range s.Attempts {
			if a.Task == key {
				same++
			}
		}
		switch {
		case same >= l.perTask:
			return refuse("limits", "%d attempts for this task in 24 hours", same)
		case len(s.Attempts) >= l.perDay:
			return refuse("limits", "%d attempts in 24 hours", len(s.Attempts))
		}
		// Else GitHub would be asked about all of them for each request.
		if len(s.Open) >= l.open && !slices.Contains(s.Open, key) && l.recent(s.Full, now) {
			return errFull(s)
		}
		s.Attempts = append(s.Attempts, attempt{key, now.Unix()})
		return nil
	})
}

// take gives the task one of the places for open PRs. When there is none left, those of the tasks that are done are free again. Without a place nothing is pushed, so the attempt does not count.
func (l ledger) take(key string, now time.Time, done func(key string) bool) error {
	var full error // Not an error of the change: what was freed is saved.
	err := l.update(func(s *state) error {
		if slices.Contains(s.Open, key) {
			return nil
		}
		if len(s.Open) >= l.open {
			s.Open = slices.DeleteFunc(s.Open, func(key string) bool {
				// GitHub may not show yet what a push has made whose answer was lost.
				return !slices.ContainsFunc(s.Attempts, func(a attempt) bool { return a.Task == key && l.recent(a.Time, now) }) && done(key)
			})
		}
		if len(s.Open) >= l.open {
			full, s.Full = errFull(s), now.Unix()
			for i, a := range slices.Backward(s.Attempts) {
				if a.Task == key {
					s.Attempts = slices.Delete(s.Attempts, i, i+1)
					break
				}
			}
			return nil
		}
		s.Open = append(s.Open, key)
		return nil
	})
	if err != nil {
		return err
	}
	return full
}

func errFull(s *state) error {
	return refuse("limits", "%d tasks have an open PR, or may have one", len(s.Open))
}

// recent is false for a time in the future: a clock that was ahead must not keep a place.
func (l ledger) recent(then int64, now time.Time) bool {
	age := now.Sub(time.Unix(then, 0))
	return age >= 0 && age < l.settle
}

// closed frees the place of a task whose PR is closed or merged.
func (l ledger) closed(project, task string) error {
	return l.update(func(s *state) error {
		s.Open = slices.DeleteFunc(s.Open, func(key string) bool { return key == project+"/"+task })
		return nil
	})
}

// branch returns what is known of the task's branch, and replaces it unless next is nil.
func (l ledger) branch(key string, next *branch) (known branch, err error) {
	err = l.update(func(s *state) error {
		if known = s.Branches[key]; next != nil {
			s.Branches[key] = *next
		}
		return nil
	})
	return known, err
}

// lock returns the way to free it, which must run before the file is closed. Closing alone is not enough: a process forked just then still has a copy.
func lock(file *os.File, rule, busy string) (free func(*error), err error) {
	if syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return nil, refuse(rule, "%s", busy)
	}
	return func(err *error) {
		if syscall.Flock(int(file.Fd()), syscall.LOCK_UN) != nil && *err == nil {
			*err = refuse(rule, "its lock cannot be freed")
		}
	}, nil
}

func (l ledger) update(change func(*state) error) (err error) {
	dir, err := os.Open(l.dir)
	if err != nil {
		return refuse("state", "its folder cannot be opened")
	}
	defer dir.Close()
	free, err := lock(dir, "state", "another door uses it")
	if err != nil {
		return err
	}
	defer free(&err)
	data, err := os.ReadFile(l.file())
	if err != nil {
		return refuse("state", "it is missing or cannot be read")
	}
	var s state
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	err = decoder.Decode(&s)
	_, end := decoder.Token()
	if err != nil || end != io.EOF || s.Attempts == nil || s.Open == nil || s.Branches == nil ||
		slices.ContainsFunc(s.Attempts, func(a attempt) bool { return a.Task == "" || a.Time <= 0 }) || slices.Contains(s.Open, "") {
		return refuse("state", "it is broken")
	}
	if err := change(&s); err != nil {
		return err
	}
	return l.save(s)
}

// save replaces the file as a whole and waits for the disk, so that a crash leaves the old state or the new one.
func (l ledger) save(s state) error {
	data, err := json.Marshal(s)
	if err == nil {
		err = writeSynced(l.file()+".new", data)
	}
	if err == nil {
		err = os.Rename(l.file()+".new", l.file())
	}
	if err == nil {
		err = syncFolder(l.dir)
	}
	if err != nil {
		return refuse("state", "it cannot be written")
	}
	return nil
}

func writeSynced(name string, data []byte) error {
	file, err := os.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, err = file.Write(data)
	return errors.Join(err, file.Sync(), file.Close())
}

func syncFolder(name string) error {
	dir, err := os.Open(name)
	if err != nil {
		return err
	}
	return errors.Join(dir.Sync(), dir.Close())
}
