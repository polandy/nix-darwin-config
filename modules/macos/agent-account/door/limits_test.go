package main

import (
	"os"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

var noon = time.Date(2026, 1, 2, 12, 0, 0, 0, time.UTC)

func newLedger(t *testing.T) ledger {
	t.Helper()
	l := ledger{dir: t.TempDir() + "/state", perTask: 12, perDay: 30, open: 4, settle: 10 * time.Minute}
	if err := l.create(); err != nil {
		t.Fatal(err)
	}
	return l
}

// expect compares an error with a refusal; an empty text means none.
func expect(t *testing.T, err error, want string) {
	t.Helper()
	got := ""
	if err != nil {
		got = err.Error()
	}
	if got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}

func TestLimitPerTask(t *testing.T) {
	l := newLedger(t)
	const want = "refused: limits: 12 attempts for this task in 24 hours"
	for range 12 {
		expect(t, l.attempt("demo", "a", noon), "")
	}
	// Nothing is kept in memory: a new ledger on the same folder is a restart.
	l = ledger{dir: l.dir, perTask: l.perTask, perDay: l.perDay, open: l.open}
	expect(t, l.attempt("demo", "a", noon.Add(24*time.Hour-time.Second)), want)
	expect(t, l.attempt("demo", "a", noon.Add(-time.Hour)), want)
	expect(t, l.attempt("other", "a", noon), "")
	expect(t, l.attempt("demo", "a", noon.Add(24*time.Hour)), "")
}

func TestLimitPerDay(t *testing.T) {
	l := newLedger(t)
	for i := range 30 {
		expect(t, l.attempt("demo", string(rune('a'+i%3)), noon), "")
	}
	expect(t, l.attempt("demo", "d", noon), "refused: limits: 30 attempts in 24 hours")
}

func TestLimitOfOpenTasks(t *testing.T) {
	l := newLedger(t)
	for _, task := range []string{"a", "b", "c", "d"} {
		expect(t, l.take("demo/"+task, noon, nil), "")
	}
	const full = "refused: limits: 4 tasks have an open PR, or may have one"
	expect(t, l.take("demo/e", noon, func(string) bool { return false }), full)
	expect(t, l.take("demo/a", noon, nil), "")
	expect(t, l.closed("demo", "b"), "")
	expect(t, l.take("demo/e", noon, nil), "")
	expectOpen(t, l, "demo/a", "demo/c", "demo/d", "demo/e")
	// What is freed stays free, even when that is not enough.
	l.open = 2
	expect(t, l.take("demo/f", noon, func(key string) bool { return key < "demo/d" }), "refused: limits: 2 tasks have an open PR, or may have one")
	expectOpen(t, l, "demo/d", "demo/e")
}

// Only who has no place, and only while there is none.
func TestFullStopsNoOthers(t *testing.T) {
	const full = "refused: limits: 1 tasks have an open PR, or may have one"
	l := newLedger(t)
	l.open = 1
	expect(t, l.take("demo/a", noon, nil), "")
	expect(t, l.take("demo/b", noon, func(string) bool { return false }), full)
	expect(t, l.attempt("demo", "b", noon), full)
	expect(t, l.attempt("demo", "a", noon), "")
	expect(t, l.closed("demo", "a"), "")
	expect(t, l.attempt("demo", "b", noon), "")
}

// A PR may be there that GitHub does not show yet; and who gets no place has made no attempt.
func TestPlaceIsKeptAtFirst(t *testing.T) {
	l := newLedger(t)
	l.open, l.perTask = 1, 1
	done := func(string) bool { return true }
	expect(t, l.attempt("demo", "a", noon), "")
	expect(t, l.take("demo/a", noon, nil), "")
	for range 2 {
		expect(t, l.attempt("demo", "b", noon), "")
		expect(t, l.take("demo/b", noon.Add(10*time.Minute-time.Second), done), "refused: limits: 1 tasks have an open PR, or may have one")
	}
	expect(t, l.attempt("demo", "a", noon), "refused: limits: 1 attempts for this task in 24 hours")
	expect(t, l.take("demo/b", noon.Add(10*time.Minute), done), "")
	expectOpen(t, l, "demo/b")
	// An attempt of a clock that was ahead keeps nothing.
	expect(t, l.attempt("demo", "b", noon.Add(time.Hour)), "")
	expect(t, l.take("demo/c", noon, done), "")
	expectOpen(t, l, "demo/c")
}

func expectOpen(t *testing.T, l ledger, want ...string) {
	t.Helper()
	expect(t, l.update(func(s *state) error {
		if !slices.Equal(s.Open, want) {
			t.Errorf("places: got %q, want %q", s.Open, want)
		}
		return nil
	}), "")
}

func TestStateIsStrict(t *testing.T) {
	const (
		unreadable = "refused: state: it is missing or cannot be read"
		broken     = "refused: state: it is broken"
	)
	for name, test := range map[string]struct {
		text, want string
	}{
		"missing":       {"-", unreadable},
		"empty":         {"", broken},
		"cut":           {`{"attempts":[],"open":[`, broken},
		"no fields":     {"{}", broken},
		"null":          {"null", broken},
		"no open":       {`{"attempts":[],"branches":{}}`, broken},
		"no branches":   {`{"attempts":[],"open":[]}`, broken},
		"unknown field": {`{"attempts":[],"open":[],"branches":{},"more":1}`, broken},
		"more text":     {`{"attempts":[],"open":[],"branches":{}} {}`, broken},
		"no time":       {`{"attempts":[{"task":"demo/a"}],"open":[],"branches":{}}`, broken},
		"no task":       {`{"attempts":[{"time":1}],"open":[],"branches":{}}`, broken},
	} {
		t.Run(name, func(t *testing.T) {
			l := newLedger(t)
			if err := os.Remove(l.file()); err != nil {
				t.Fatal(err)
			}
			if test.text != "-" {
				if err := os.WriteFile(l.file(), []byte(test.text), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			expect(t, l.attempt("demo", "a", noon), test.want)
			if data, _ := os.ReadFile(l.file()); test.text != "-" && string(data) != test.text {
				t.Errorf("the state was changed to %s", data)
			}
		})
	}
}

func TestStateIsMadeOnce(t *testing.T) {
	l := newLedger(t)
	expect(t, l.create(), "refused: state: its folder exists or cannot be made")
	expect(t, ledger{dir: l.dir + "/none"}.attempt("demo", "a", noon), "refused: state: its folder cannot be opened")
}

func TestStateIsLocked(t *testing.T) {
	l := newLedger(t)
	dir, err := os.Open(l.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	if err := syscall.Flock(int(dir.Fd()), syscall.LOCK_EX); err != nil {
		t.Fatal(err)
	}
	expect(t, l.attempt("demo", "a", noon), "refused: state: another door uses it")
}

// A process forked while the lock is held has a copy of the descriptor until it runs its program.
func TestLockIsFreedForEveryCopy(t *testing.T) {
	name := t.TempDir() + "/lock"
	if err := os.WriteFile(name, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		file, err := os.Open(name)
		if err != nil {
			t.Fatal(err)
		}
		free, err := lock(file, "state", "busy")
		if err != nil {
			t.Fatal(err)
		}
		copied, err := syscall.Dup(int(file.Fd()))
		if err != nil {
			t.Fatal(err)
		}
		defer syscall.Close(copied)
		free(&err)
		expect(t, err, "")
		file.Close()
		free(&err)
		expect(t, err, "refused: state: its lock cannot be freed")
	}
}

// An attempt that cannot be written down must not be made.
func TestAttemptIsWrittenFirst(t *testing.T) {
	l := newLedger(t)
	if err := os.Mkdir(l.file()+".new", 0o700); err != nil {
		t.Fatal(err)
	}
	expect(t, l.attempt("demo", "a", noon), "refused: state: it cannot be written")
	if err := os.Remove(l.file() + ".new"); err != nil {
		t.Fatal(err)
	}
	expect(t, l.attempt("demo", "a", noon), "")
	data, err := os.ReadFile(l.file())
	if err != nil || strings.Count(string(data), `"task":"demo/a"`) != 1 {
		t.Errorf("%s, %v", data, err)
	}
}
