package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// first is the time in the names of the work folder; files leaves it out.
var first = strconv.FormatInt(noon.UnixNano(), 10)

// pass is one run. It compares the log, without time and with TIP for the commit, and what is in the spool folder afterwards.
func (f *runFixture) pass(log, files string) {
	f.Helper()
	f.out.Reset()
	f.r.stuck = 0 // Each run is a process of its own.
	expect(f.T, f.r.run(f.ctx), "")
	if got := strings.NewReplacer(`"time":"2026-01-02T12:00:00Z",`, "", f.tip, "TIP", "\n", "").Replace(f.out.String()); got != log {
		f.Errorf("log:  %s\nwant: %s", got, log)
	}
	f.files(files)
}

func (f *runFixture) files(want string) {
	f.Helper()
	got, _ := filepath.Glob(f.dir + "/spool/*/*")
	if text := strings.NewReplacer(f.dir+"/spool/", "", first+".", "").Replace(strings.Join(got, " ")); text != want {
		f.Errorf("files: %s\nwant:  %s", text, want)
	}
}

func (f *runFixture) answer(want string) {
	f.Helper()
	name := f.r.out + "/one.json"
	data, _ := os.ReadFile(name)
	if info, err := os.Stat(name); err != nil || info.Mode().Perm() != 0o640 || string(data) != want {
		f.Errorf("answer: %s, %v, want %s", data, err, want)
	}
}

const (
	published = `{"result":"published","project":"demo","task":"kind-panda","commit":"TIP","pr":5}`
	badFile   = `{"result":"refused","rule":"file"}`
	late      = `{"refused":"refused: time: it took too long or was stopped"}`
	stuck     = `{"result":"stuck","count":1}`
)

func TestRunAnswersOnce(t *testing.T) {
	f := newRun(t)
	f.pass(published, "out/one.json")
	f.answer(`{"pr":5}`)
	f.drop("in/one.req")
	f.pass(`{"result":"refused","rule":"id"}`, "out/one.json")
	f.answer(`{"pr":5}`)
	// The id of a request that still waits is taken as well.
	f.write("spool/work/"+first+".1.two", "the first")
	f.drop("in/two.req")
	f.pass(`{"result":"refused","rule":"id"}`+badFile, "out/one.json out/two.json")
}

func TestRunEmptiesTheFolder(t *testing.T) {
	f := newRun(t)
	in := f.r.in
	for _, name := range []string{"zero.req", ".young.req", ".old.req", ".ahead.req", "other", "UP.req", "a b.req"} {
		f.write("spool/in/"+name, "secret words")
	}
	if err := errors.Join(
		os.Chtimes(in+"/zero.req", noon, noon), // Older than the good one.
		os.Chtimes(in+"/.young.req", noon, noon.Add(-writing+time.Second)), os.Chtimes(in+"/.old.req", noon, noon.Add(-writing)), os.Chtimes(in+"/.ahead.req", noon, noon.Add(writing)),
		os.Symlink(f.dir+"/words", in+"/link.req"), os.Symlink("/none", in+"/gone"), syscall.Mkfifo(in+"/pipe.req", 0o600),
		os.MkdirAll(in+"/folder.req/more", 0o755), os.Mkdir(in+"/held", 0o755), os.WriteFile(in+"/held/file", nil, 0o600), os.Chmod(in+"/held", 0o555),
	); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(in+"/.junk-"+first+".0", 0o755) })
	f.pass(badFile+published+stuck, "in/.junk-6 in/.young.req out/one.json out/zero.json")
	f.pass(stuck, "in/.junk-0 in/.young.req out/one.json out/zero.json")
	if _, err := os.Stat(f.dir + "/words"); err != nil {
		t.Error("the link was followed")
	}
}

// A good request that comes while others are at work, under the name of an entry that is to be removed.
func TestRunKeepsNewRequest(t *testing.T) {
	f := newRun(t)
	if err := errors.Join(os.Symlink("/none", f.r.in+"/two.req"), os.Mkdir(f.r.in+"/three.req", 0o555)); err != nil {
		t.Fatal(err)
	}
	f.onGit(`case "$*" in *ls-remote*) echo x > ` + f.r.in + "/two.req; echo x > " + f.r.in + "/three.req;; esac")
	f.pass(published, "in/three.req in/two.req out/one.json")
}

// The good request comes between the look at the entry and its removal.
func TestRunTakesReplacement(t *testing.T) {
	for _, make := range []func(string) error{func(path string) error { return os.Symlink("/none", path) }, func(path string) error { return os.Mkdir(path, 0o755) }} {
		f := newRun(t)
		path := f.r.in + "/two.req"
		if err := errors.Join(make(path), os.Chtimes(f.r.in+"/one.req", noon, noon)); err != nil {
			t.Fatal(err)
		}
		f.r.now = sync.OnceValue(func() time.Time {
			os.Remove(path)
			f.write("spool/in/two.req", "x")
			return noon
		})
		f.pass(published+badFile, "out/one.json out/two.json")
	}
}

func TestAnswerAppearsAsAWhole(t *testing.T) {
	f := newRun(t)
	// The same file before and after: a name that readers do not look at.
	f.onGit(`case "$*" in *ls-remote*) : > ` + f.r.out + "/.one.json; ln " + f.r.out + "/.one.json " + f.dir + "/half;; esac")
	f.pass(published, "out/one.json")
	half, _ := os.Stat(f.dir + "/half")
	if answer, err := os.Stat(f.r.out + "/one.json"); err != nil || !os.SameFile(half, answer) {
		t.Errorf("it was not written under a dot name: %v", err)
	}
}

// The judge gets every new main without a request; the clone's packs are joined when there are too many.
func TestRunBringsMain(t *testing.T) {
	f := newRun(t)
	os.Remove(f.r.in + "/one.req")
	f.r.packs = 2
	tip := f.base
	for i, packs := range []int{1, 2, 1, 1} {
		if i < 3 {
			tip = f.object(f.remote, "commit", fmt.Sprintf("tree %s\nparent %s\nauthor %s\ncommitter %s\n\n%d\n", f.treeWith(f.remote, "file", fmt.Sprint(i)), tip, who, who, i))
			f.run(f.remote, "", "update-ref", "refs/heads/main", tip)
		}
		before, _ := os.Stat(f.dir + "/main/demo.bundle")
		f.pass("", "")
		after, err := os.Stat(f.dir + "/main/demo.bundle")
		if err != nil || after.Mode().Perm() != 0o640 || os.SameFile(before, after) != (i == 3) {
			t.Errorf("%d: the bundle: %v, %v", i, after, err)
		}
		if got := f.run(f.clone, "", "bundle", "list-heads", f.dir+"/main/demo.bundle"); got != tip+" refs/heads/main" {
			t.Errorf("%d: it has %s, not %s", i, got, tip)
		}
		if list, _ := filepath.Glob(f.clone + "/objects/pack/*.pack"); len(list) != packs {
			t.Errorf("%d: %d packs, not %d", i, len(list), packs)
		}
	}
	if list, _ := os.ReadDir(f.dir + "/main"); len(list) != 1 {
		t.Errorf("left: %v", list)
	}
}

// Whatever lies in -main is replaced, neither followed nor waited for.
func TestMainIsNotMisled(t *testing.T) {
	for name, plant := range map[string]func(f *runFixture, path string) error{
		"link": func(f *runFixture, path string) error { return os.Symlink(f.p.app.key, path) },
		"link to a bundle": func(f *runFixture, path string) error {
			f.write("bundle", "# v2 git bundle\n"+f.base+" refs/heads/main\n\n")
			return os.Symlink(f.dir+"/bundle", path)
		},
		"pipe": func(_ *runFixture, path string) error { return syscall.Mkfifo(path, 0o600) },
		"pipe with a writer": func(f *runFixture, path string) error {
			err := syscall.Mkfifo(path, 0o600)
			writer, openErr := os.OpenFile(path, os.O_RDWR, 0)
			f.Cleanup(func() { writer.Close() })
			return errors.Join(err, openErr)
		},
		"folder": func(_ *runFixture, path string) error { return os.Mkdir(path, 0o755) },
	} {
		t.Run(name, func(t *testing.T) {
			f := newRun(t)
			os.Remove(f.r.in + "/one.req")
			path := f.dir + "/main/demo.bundle"
			if err := plant(f, path); err != nil {
				t.Fatal(err)
			}
			f.onGit("ln -sf " + f.p.app.key + " " + f.dir + "/main/.demo.bundle") // Also after the start of the run.
			before, _ := os.ReadFile(f.p.app.key)
			over, stop := context.WithCancel(t.Context())
			stop()
			log := map[string]string{"folder": `{"result":"main","rule":"bundle","project":"demo"}`}[name]
			if _, err := finish(over, 10*time.Second, func() (string, error) { return "", f.r.run(f.ctx) }); err != nil || !strings.Contains(f.out.String(), strings.TrimPrefix(log, "{")) || (log == "") != (f.out.Len() == 0) {
				t.Fatalf("%v, log: %s", err, &f.out)
			}
			info, err := os.Lstat(path)
			if name != "folder" && (err != nil || info.Mode() != 0o640) {
				t.Errorf("%v, %v", info, err)
			}
			after, _ := os.ReadFile(f.p.app.key)
			if key, err := os.Stat(f.p.app.key); err != nil || key.Mode().Perm() != 0o600 || string(after) != string(before) {
				t.Errorf("the link was followed: %v", err)
			}
		})
	}
}

// A check that was taken over plants a link where the bundle used to be made.
func TestBundleIsNotMadeBesideTheCheck(t *testing.T) {
	for _, name := range []string{"state/state.json", "key.pem"} {
		t.Run(name, func(t *testing.T) {
			f := newRun(t)
			target := f.p.app.key
			if name != "key.pem" {
				target = f.p.ledger.file()
			}
			f.onCheck("ln -s " + target + " " + f.r.work + "/demo.bundle")
			f.onGit(`case "$*" in *" bundle "*) cp ` + target + " " + f.dir + "/before; echo " + f.p.ledger.dir + "/main-*.half > " + f.dir + "/half;; esac")
			f.pass(published, "out/one.json work/demo.bundle")
			// A name that the shell found, not its pattern: made where the check cannot swap it.
			if half, err := os.ReadFile(f.dir + "/half"); err != nil || strings.Contains(string(half), "*") {
				t.Errorf("no half bundle in the state folder: %s, %v", half, err)
			}
			before, err := os.ReadFile(f.dir + "/before")
			after, _ := os.ReadFile(target)
			if info, statErr := os.Lstat(target); errors.Join(err, statErr) != nil || info.Mode() != 0o600 || string(after) != string(before) {
				t.Errorf("the link was followed: %v, %v", info, err)
			}
			if info, err := os.Lstat(f.dir + "/main/demo.bundle"); err != nil || info.Mode() != 0o640 {
				t.Fatalf("%v, %v", info, err)
			}
			f.run(f.clone, "", "bundle", "verify", "-q", f.dir+"/main/demo.bundle")
		})
	}
}

func TestHalfBundlesAreRemoved(t *testing.T) {
	f := newRun(t)
	left := []string{f.p.ledger.dir + "/main-1.half", f.p.ledger.dir + "/main-2.half"}
	if err := errors.Join(os.WriteFile(left[0], nil, 0o600), os.Symlink(f.p.app.key, left[1])); err != nil {
		t.Fatal(err)
	}
	f.pass(published, "out/one.json")
	for _, path := range left {
		if _, err := os.Lstat(path); err == nil {
			t.Errorf("%s is still there", path)
		}
	}
	if info, err := os.Stat(f.p.app.key); err != nil || info.Mode().Perm() != 0o600 || info.Size() == 0 {
		t.Errorf("the link was followed: %v, %v", info, err)
	}
}

func TestBundleFails(t *testing.T) {
	for _, code := range []string{"0", "1"} { // Git fails, or says nothing of it.
		f := newRun(t)
		os.Remove(f.r.in + "/one.req")
		f.write("main/demo.bundle", "old")
		f.onGit(`case "$*" in *" bundle "*) for a; do case "$a" in *.bundle) echo half > "$a";; esac; done; echo half; exit ` + code + ";; esac")
		f.pass(`{"result":"main","rule":"bundle","project":"demo"}`, "")
		if data, _ := os.ReadFile(f.dir + "/main/demo.bundle"); string(data) != "old" {
			t.Errorf("the old one is now %q", data)
		}
		if left, _ := filepath.Glob(f.p.ledger.dir + "/*.half"); len(left) != 0 {
			t.Errorf("left: %q", left)
		}
	}
}

func TestMainIsSkipped(t *testing.T) {
	f := newRun(t)
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	f.ctx, f.r.limit = ctx, time.Hour
	f.pass(`{"result":"main","rule":"skipped"}`, "work/0.one")
}

// The project that was looked at longest ago is the first.
func TestMainsTakeTurns(t *testing.T) {
	f := newRun(t)
	os.Remove(f.r.in + "/one.req")
	f.write("projects.json", `{"a": "owner/a", "b": "owner/b"}`)
	line := func(project string) string { return `{"result":"main","rule":"fetch","project":"` + project + `"}` }
	f.pass(line("a")+line("b"), "")
	if err := os.Chtimes(f.p.clones+"/b.git", noon, noon.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	os.Chtimes(f.p.clones+"/a.git", noon, noon.Add(-time.Minute))
	f.pass(line("b")+line("a"), "")
	if info, err := os.Stat(f.p.clones + "/b.git"); err != nil || info.ModTime().Before(noon) {
		t.Errorf("it does not count as looked at: %v", err)
	}
}

// What hangs may have the clone, so main waits too. The time of the run itself is not over here.
func TestNoMainAfterHung(t *testing.T) {
	f := newRun(t)
	pipe := f.dir + "/pipe"
	if err := syscall.Mkfifo(pipe, 0o600); err != nil {
		t.Fatal(err)
	}
	f.r.fetcher.projects, f.p.projects = pipe, f.dir+"/none" // A step for main would log that there is no list.
	f.r.limit, f.r.grace = time.Millisecond, 20*time.Millisecond
	calls := 0
	f.r.now = func() time.Time {
		if calls++; calls == 3 { // The log line, after the hang: nothing after it must race the short grace.
			f.r.grace = time.Hour
		}
		return noon
	}
	expect(t, f.r.run(f.ctx), "refused: run: a request hangs, and may still have the locks")
	if strings.Contains(f.out.String(), `"main"`) {
		t.Errorf("log: %s", &f.out)
	}
	if file, err := os.OpenFile(pipe, os.O_WRONLY, 0); err == nil { // Lets it end.
		file.Close()
	}
}

// What goes wrong with the packs is logged and costs nothing else.
func TestRunCannotRepack(t *testing.T) {
	f := newRun(t)
	f.r.packs = -1
	f.onGit(`case "$*" in *" repack "*) exit 1;; esac`)
	f.pass(published+`{"result":"main","rule":"repack","project":"demo"}`, "out/one.json")
}

// An earlier run can leave any number of entries: they wait for the requests, and are not removed all at once.
func TestRunManyLeftovers(t *testing.T) {
	f := newRun(t)
	f.write("spool/work/junk-7", "")
	f.onGit(`case "$*" in *ls-remote*) cp ` + f.r.work + "/junk-7 " + f.dir + "/late;; esac")
	f.pass(published, "out/one.json")
	if _, err := os.Stat(f.dir + "/late"); err != nil {
		t.Error("it was removed before the request")
	}
	f.r.grace = 0
	before := runtime.NumGoroutine()
	f.r.remove(slices.Repeat([]string{f.dir + "/none"}, 50000)...)
	if n := runtime.NumGoroutine() - before; n > removers {
		t.Errorf("%d at once", n)
	}
	if f.r.stuck == 0 {
		t.Error("what is left over is not counted")
	}
}

// failing counts the lines that it does not take.
type failing int

func (n *failing) Write([]byte) (int, error) { *n++; return 0, io.ErrClosedPipe }

func TestRunGivesUpTheLog(t *testing.T) {
	f := newRun(t)
	var lines failing
	f.r.log = &lines
	f.write("spool/in/two.req", "bad")
	f.pass("", "out/one.json out/two.json")
	if lines != 1 {
		t.Errorf("%d lines", lines)
	}
}

// What cannot be moved stays where it is, and the next run takes it.
func TestRunCannotMove(t *testing.T) {
	f := newRun(t)
	os.Chmod(f.r.in, 0o555)
	f.pass(stuck, "in/one.req")
	os.Chmod(f.r.in, 0o755)
	f.pass(published, "out/one.json")
}

func TestRunTriesAgain(t *testing.T) {
	status := func(code int, text string) func(*runFixture) {
		return func(f *runFixture) {
			f.pushFixture.answer = func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(code); io.WriteString(w, text) }
		}
	}
	for name, test := range map[string]struct {
		rule, known string
		tries       int
		change      func(f *runFixture)
	}{
		"fetch":  {"fetch", "", 3, func(f *runFixture) { os.RemoveAll(f.remote) }},
		"github": {"github", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 3, status(502, "")},
		"token":  {"token", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 3, status(201, "{}")},
		"time":   {"time", "", 3, func(f *runFixture) { f.r.limit = 1 }},
		"words":  {"words", `,"project":"demo"`, 1, func(f *runFixture) { f.req["body"] = "At home.example"; f.drop("in/one.req") }},
		"check":  {"check", `,"project":"demo"`, 1, func(f *runFixture) { f.onCheck("exit 1") }},
		// On the word of the check alone: that must not wait for ever.
		"off":    {"off", `,"project":"demo"`, 3, func(f *runFixture) { f.onCheck("echo 'refused: off: x'; exit 1") }},
		"limits": {"limits", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 1, func(f *runFixture) { f.p.ledger.perDay = 0 }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			test.change(f)
			main := "" // It fails for the same reason.
			if name == "fetch" || name == "time" {
				main = `{"result":"main","rule":"` + name + `","project":"demo"}`
			}
			for try := 1; try < test.tries; try++ {
				f.pass(`{"result":"waits","rule":"`+test.rule+`"`+test.known+"}"+main, "work/"+strconv.Itoa(try)+".one")
			}
			f.pass(`{"result":"refused","rule":"`+test.rule+`"`+test.known+"}"+main, "out/one.json")
			if data, _ := os.ReadFile(f.r.out + "/one.json"); !strings.HasPrefix(string(data), `{"refused":"refused: `+test.rule+": ") {
				t.Errorf("answer: %s", data)
			}
		})
	}
}

func TestRunWhileOff(t *testing.T) {
	f := newRun(t)
	f.write("door-off", "")
	f.pass("", "work/0.one")
	os.Remove(f.p.off)
	f.onGit(`case "$*" in *ls-remote*) : > ` + f.p.off + ";; esac")
	f.pass(`{"result":"waits","rule":"off","project":"demo","task":"kind-panda","commit":"TIP"}`, "work/0.one")
	os.Remove(f.p.off)
	f.onGit("")
	off := f.p.off
	f.p.off = f.dir + "/none/off"
	expect(t, f.r.run(f.ctx), "refused: off: it cannot be seen whether the door is switched off")
	f.p.off = off
	f.pass(published, "out/one.json")
}

// Each case is what a run leaves that is killed after this step.
func TestRunAfterCrash(t *testing.T) {
	half := func(f *runFixture) {
		f.write("spool/out/.one.json", `{"p`)
		f.write("spool/out/.gone.json", `{"p`)
		os.MkdirAll(f.r.work+"/check-1/quarantine", 0o755)
	}
	for name, test := range map[string]struct {
		log, answer string
		pulls       []string
		leave       func(f *runFixture)
	}{
		"moved":      {published, `{"pr":5}`, []string{"POST"}, func(f *runFixture) { f.drop("work/" + first + ".0.one") }},
		"tried":      {published, `{"pr":5}`, []string{"POST"}, func(f *runFixture) { f.drop("work/" + first + ".1.one"); half(f) }},
		"tried last": {`{"result":"refused","rule":"time"}`, late, nil, func(f *runFixture) { f.drop("work/" + first + ".3.one"); half(f) }},
		"pushed": {published, `{"pr":5}`, []string{"POST", "PATCH"}, func(f *runFixture) {
			f.drop("in/one.req")
			f.onGit(`case "$*" in *ls-remote*) chmod 555 ` + f.r.out + ";; esac")
			expect(f.T, f.r.run(f.ctx), "refused: run: the answer cannot be written")
			f.onGit("")
			os.Chmod(f.r.out, 0o755)
			f.files("work/1.one")
			half(f)
		}},
		"answered": {"", `{"pr":5}`, []string{"POST"}, func(f *runFixture) {
			f.drop("in/one.req")
			f.pass(published, "out/one.json")
			f.drop("work/" + first + ".1.one")
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			os.Remove(f.r.in + "/one.req")
			test.leave(f)
			f.pass(test.log, "out/one.json")
			f.answer(test.answer)
			var calls []string
			for _, call := range f.pushFixture.log {
				method, _, _ := strings.Cut(call, " ")
				calls = append(calls, method)
			}
			if strings.Join(calls, " ") != strings.Join(test.pulls, " ") {
				t.Errorf("PRs: %q, want %q", calls, test.pulls)
			}
		})
	}
}

func TestRunOneAtATime(t *testing.T) {
	f := newRun(t)
	flock := func(path string) *os.File {
		file, err := os.OpenFile(path, os.O_CREATE, 0o600)
		if err != nil || syscall.Flock(int(file.Fd()), syscall.LOCK_EX) != nil {
			t.Fatal(err)
		}
		return file
	}
	other := flock(f.p.ledger.dir + "/run.lock")
	f.pass(`{"result":"busy"}`, "in/one.req")
	other.Close()
	work, err := os.Open(f.r.work) // What the check could lock.
	if err != nil || syscall.Flock(int(work.Fd()), syscall.LOCK_EX) != nil {
		t.Fatal(err)
	}
	defer work.Close()
	f.pass(published, "out/one.json")
}

// A slow request uses up its own time only, and comes after the others in the next run.
func TestRunSlowRequest(t *testing.T) {
	f := newRun(t)
	now := noon
	f.p.now = func() time.Time { now = now.Add(time.Second); return now }
	queue := func(want string) {
		t.Helper()
		f.out.Reset()
		expect(t, f.r.run(f.ctx), "")
		list, _ := os.ReadDir(f.r.work)
		var got []string
		for _, file := range list {
			got = append(got, file.Name()[len(first)+1:])
		}
		if strings.Join(got, " ") != want {
			t.Errorf("queue: %q, want %s; %s", got, want, &f.out)
		}
	}
	f.drop("in/two.req")
	if err := os.Chtimes(f.r.in+"/one.req", noon, noon); err != nil {
		t.Fatal(err)
	}
	f.r.limit = 1
	queue("1.one 1.two")
	// No time is left for a whole try.
	short, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	f.ctx, f.r.limit = short, time.Hour
	queue("1.one 1.two")
	// The run is stopped during the first one.
	f.ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	f.fault = func(http.ResponseWriter, *http.Request) bool { cancel(); return false }
	queue("1.two 2.one")
	f.ctx, f.fault = t.Context(), nil
	queue("")
}

// What hangs may still have the locks: nothing else is tried, and the next run begins with the others.
func TestRunStopsWhenHung(t *testing.T) {
	f := newRun(t)
	ctx, cancel := context.WithCancel(t.Context())
	release := make(chan bool)
	var calls atomic.Int32
	f.r.now = func() time.Time {
		if calls.Add(1) == 3 { // The push: after the stamps of the move and the try.
			f.r.grace = time.Hour // That for the hang is taken already; what comes after it must not race a short one.
			cancel()
			<-release
		}
		return noon
	}
	f.r.grace = 20 * time.Millisecond
	expect(t, f.r.run(ctx), "refused: run: a request hangs, and may still have the locks")
	if got := f.out.String(); got != `{"time":"2026-01-02T12:00:00Z","result":"waits","rule":"time"}`+"\n" {
		t.Errorf("log: %s", got) // Without what the request could still write to.
	}
	close(release)
	// The push frees this lock when it has written its last file.
	key, err := os.Open(f.p.app.key)
	if err != nil || syscall.Flock(int(key.Fd()), syscall.LOCK_EX) != nil {
		t.Fatal(err)
	}
	key.Close()
	if list, _ := filepath.Glob(f.r.work + "/*.one"); len(list) != 1 || filepath.Base(list[0]) != first+".1.one" {
		t.Errorf("queue: %q", list)
	}
}

// Without a place for answers or quarantine no try is counted.
func TestRunWithoutPlace(t *testing.T) {
	f := newRun(t)
	os.Chmod(f.r.out, 0o555)
	expect(t, f.r.run(f.ctx), "refused: run: the folder for the answers cannot be written")
	os.Chmod(f.r.out, 0o755)
	f.files("in/one.req")
	f.drop("work/" + first + ".0.one")
	os.Chmod(f.r.work, 0o555)
	expect(t, f.r.run(f.ctx), "refused: run: the quarantine has no place")
	os.Chmod(f.r.work, 0o755)
	f.files("in/one.req work/0.one")
}

// A pipe or a link in place of a folder neither holds up the run nor leads it elsewhere.
func TestRunFolders(t *testing.T) {
	for _, name := range []string{"in", "out", "work"} {
		f := newRun(t)
		path := f.dir + "/spool/" + name
		if err := errors.Join(os.Rename(path, path+".old"), syscall.Mkfifo(path, 0o600)); err != nil {
			t.Fatal(err)
		}
		if f.r.run(f.ctx) == nil {
			t.Errorf("%s: a pipe is taken", name)
		}
		if err := errors.Join(os.Remove(path), os.Symlink(path+".old", path)); err != nil {
			t.Fatal(err)
		}
		if f.r.run(f.ctx) == nil {
			t.Errorf("%s: a link is followed", name)
		}
	}
}

// A log or a result that nobody reads changes nothing and holds up nobody.
func TestNobodyReads(t *testing.T) {
	for _, state := range []string{"full", "closed"} {
		pipe := func(t *testing.T) *os.File {
			reader, writer, err := os.Pipe()
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { reader.Close(); writer.Close() })
			if state == "closed" {
				reader.Close()
			} else {
				writer.SetWriteDeadline(time.Now().Add(100 * time.Millisecond))
				writer.Write(make([]byte, 1<<20)) // As much as fits.
			}
			return writer
		}
		t.Run("log "+state, func(t *testing.T) {
			f := newRun(t)
			f.write("spool/in/two.req", "bad")
			cmd := exec.CommandContext(t.Context(), os.Args[0], f.args("-grace", "1s", "-child", f.dir+"/sandbox")...)
			cmd.Stderr = pipe(t)
			if err := cmd.Run(); err != nil {
				t.Error(err)
			}
			f.answer(`{"pr":5}`)
			f.files("out/one.json out/two.json")
		})
		t.Run("result "+state, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second) // Only when the test fails.
			defer cancel()
			cmd := exec.CommandContext(ctx, os.Args[0], "setup", "-timeout", "100ms", "-grace", "100ms", "-state", t.TempDir()+"/state")
			cmd.Stdout = pipe(t)
			cmd.Stderr = cmd.Stdout
			cmd.Run()
			if code := cmd.ProcessState.ExitCode(); code != 1 {
				t.Errorf("exit code %d", code)
			}
		})
	}
}

func (f *runFixture) args(more ...string) []string {
	return append([]string{"run", "-projects", f.p.projects, "-git", f.p.git, "-off", f.p.off, "-key", f.p.app.key, "-state", f.p.ledger.dir, "-api", f.p.app.api,
		"-git-url", f.p.gitURL, "-app", "client", "-installation", "7", "-owner", fmt.Sprint(os.Getuid()), "-clones", f.p.clones, "-words", f.dir + "/words",
		"-in", f.r.in, "-out", f.r.out, "-work", f.r.work, "-main", f.r.bundles}, more...)
}

func TestSpoolCommand(t *testing.T) {
	f := newRun(t)
	for _, child := range [][]string{nil, {"-child", "relative"}} {
		if code, out := command(local, f.args(child...)...); code != 2 {
			t.Errorf("%q: %d %s", child, code, out)
		}
	}
	if code, out := command(local, f.args("-child", "/bin/sh", "-child", f.dir+"/sandbox")...); code != 0 || out != "" {
		t.Errorf("%d %s", code, out)
	}
	f.answer(`{"pr":5}`)
}
