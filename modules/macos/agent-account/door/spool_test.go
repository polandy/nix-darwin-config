package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

type spoolFixture struct {
	*pushFixture
	r   runner
	out bytes.Buffer // The log.
}

func newSpool(t *testing.T) *spoolFixture {
	f := &spoolFixture{pushFixture: newPush(t)}
	dir := f.dir + "/spool"
	if err := errors.Join(os.Mkdir(dir, 0o755), os.Mkdir(dir+"/in", 0o755), os.Mkdir(dir+"/out", 0o755), os.Mkdir(dir+"/work", 0o755)); err != nil {
		t.Fatal(err)
	}
	f.r = runner{
		publisher: &f.p, fetcher: fetcher{f.p.projects, f.dir + "/clones", f.p.git, f.p.gitURL, f.p.off, maxFetch},
		owner: uint(os.Getuid()), words: []string{f.dir + "/words"}, in: dir + "/in", out: dir + "/out", work: dir + "/work", limit: time.Minute, grace: time.Minute, log: &f.out,
	}
	f.onCheck("")
	f.drop("in/one.req")
	return f
}

// onCheck runs the shell code around the check, which is "$@".
func (f *spoolFixture) onCheck(code string) {
	f.write("sandbox", scriptHead+code+"\nexec \"$@\"\n")
	if err := os.Chmod(f.dir+"/sandbox", 0o755); err != nil {
		f.Fatal(err)
	}
	f.r.child = []string{f.dir + "/sandbox", os.Args[0]}
}

func (f *spoolFixture) drop(name string) {
	line, _ := json.Marshal(f.req)
	f.write("spool/"+name, string(line)+"\n"+string(f.bundle))
}

// pass is one run. It compares the log, without time and with TIP for the commit, and what is in the spool folder afterwards.
func (f *spoolFixture) pass(log, files string) {
	f.Helper()
	f.out.Reset()
	f.r.stuck.Store(0) // Each run is a process of its own.
	f.r.late = false
	expect(f.T, f.r.run(f.ctx), "")
	if got := strings.NewReplacer(`"time":"2026-01-02T12:00:00Z",`, "", f.tip, "TIP", "\n", "").Replace(f.out.String()); got != log {
		f.Errorf("log:  %s\nwant: %s", got, log)
	}
	f.files(files)
}

func (f *spoolFixture) files(want string) {
	f.Helper()
	got, _ := filepath.Glob(f.dir + "/spool/*/*")
	if text := strings.ReplaceAll(strings.Join(got, " "), f.dir+"/spool/", ""); text != want {
		f.Errorf("files: %s\nwant:  %s", text, want)
	}
}

func (f *spoolFixture) answer(want string) {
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
	f := newSpool(t)
	f.pass(published, "out/one.json")
	f.answer(`{"pr":5}`)
	f.drop("in/one.req")
	f.pass(`{"result":"refused","rule":"id"}`, "out/one.json")
	f.answer(`{"pr":5}`)
	// The id of a request that still waits is taken as well.
	f.write("spool/work/two.1", "the first")
	f.drop("in/two.req")
	f.pass(`{"result":"refused","rule":"id"}`+badFile, "out/one.json out/two.json")
}

func TestRunEmptiesTheFolder(t *testing.T) {
	f := newSpool(t)
	in := f.r.in
	for _, name := range []string{"first.req", ".young.req", ".old.req", "other", "UP.req", "a b.req"} {
		f.write("spool/in/"+name, "secret words")
	}
	if err := errors.Join(
		os.Chtimes(in+"/first.req", noon, noon), // Older than the good one.
		os.Chtimes(in+"/.young.req", noon, noon.Add(-writing+time.Second)), os.Chtimes(in+"/.old.req", noon, noon.Add(-writing)),
		os.Symlink(f.dir+"/words", in+"/link.req"), os.Symlink("/none", in+"/gone"), syscall.Mkfifo(in+"/pipe.req", 0o600),
		os.MkdirAll(in+"/folder.req/more", 0o755), os.Mkdir(in+"/held", 0o755), os.WriteFile(in+"/held/file", nil, 0o600), os.Chmod(in+"/held", 0o555),
	); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(in+"/held", 0o755) })
	f.pass(badFile+published+stuck, "in/.young.req in/held out/first.json out/one.json")
	f.pass(stuck, "in/.young.req in/held out/first.json out/one.json")
	if _, err := os.Stat(f.dir + "/words"); err != nil {
		t.Error("the link was followed")
	}
}

// What cannot be moved stays where it is, and the next run takes it.
func TestRunCannotMove(t *testing.T) {
	f := newSpool(t)
	os.Chmod(f.r.in, 0o555)
	f.pass(stuck, "in/one.req")
	os.Chmod(f.r.in, 0o755)
	f.pass(published, "out/one.json")
}

func TestRunTriesAgain(t *testing.T) {
	status := func(code int, text string) func(*spoolFixture) {
		return func(f *spoolFixture) {
			f.pushFixture.answer = func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(code); io.WriteString(w, text) }
		}
	}
	for name, test := range map[string]struct {
		rule, known string
		tries       int
		change      func(f *spoolFixture)
	}{
		"fetch":  {"fetch", "", 3, func(f *spoolFixture) { os.RemoveAll(f.remote) }},
		"github": {"github", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 3, status(502, "")},
		"token":  {"token", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 3, status(201, "{}")},
		"time":   {"time", "", 3, func(f *spoolFixture) { f.r.limit = 1 }},
		"words":  {"words", `,"project":"demo"`, 1, func(f *spoolFixture) { f.req["body"] = "At home.example"; f.drop("in/one.req") }},
		"check":  {"check", `,"project":"demo"`, 1, func(f *spoolFixture) { f.onCheck("exit 1") }},
		"limits": {"limits", `,"project":"demo","task":"kind-panda","commit":"TIP"`, 1, func(f *spoolFixture) { f.p.ledger.perDay = 0 }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newSpool(t)
			test.change(f)
			for try := 1; try < test.tries; try++ {
				f.pass(`{"result":"waits","rule":"`+test.rule+`"`+test.known+"}", "work/one."+string(rune('0'+try)))
			}
			f.pass(`{"result":"refused","rule":"`+test.rule+`"`+test.known+"}", "out/one.json")
			if data, _ := os.ReadFile(f.r.out + "/one.json"); !strings.HasPrefix(string(data), `{"refused":"refused: `+test.rule+": ") {
				t.Errorf("answer: %s", data)
			}
		})
	}
}

func TestRunWhileOff(t *testing.T) {
	f := newSpool(t)
	f.write("door-off", "")
	f.pass("", "work/one.0")
	os.Remove(f.p.off)
	f.onGit(`case "$*" in *ls-remote*) : > ` + f.p.off + ";; esac")
	f.pass(`{"result":"waits","rule":"off","project":"demo","task":"kind-panda","commit":"TIP"}`, "work/one.0")
	os.Remove(f.p.off)
	f.onGit("")
	f.pass(published, "out/one.json")
}

// Each case is what a run leaves that is killed after this step.
func TestRunAfterCrash(t *testing.T) {
	half := func(f *spoolFixture) {
		f.write("spool/out/.one.json", `{"p`)
		os.MkdirAll(f.r.work+"/check-1/quarantine", 0o755)
	}
	for name, test := range map[string]struct {
		log, answer string
		pulls       []string
		leave       func(f *spoolFixture)
	}{
		"moved":      {published, `{"pr":5}`, []string{"POST"}, func(f *spoolFixture) { f.drop("work/one.0") }},
		"tried":      {published, `{"pr":5}`, []string{"POST"}, func(f *spoolFixture) { f.drop("work/one.1"); half(f) }},
		"tried last": {`{"result":"refused","rule":"time"}`, late, nil, func(f *spoolFixture) { f.drop("work/one.3"); half(f) }},
		"pushed": {published, `{"pr":5}`, []string{"POST", "PATCH"}, func(f *spoolFixture) {
			f.drop("in/one.req")
			os.Chmod(f.r.out, 0o555)
			expect(f.T, f.r.run(f.ctx), "refused: run: the answer cannot be written")
			os.Chmod(f.r.out, 0o755)
			f.files("work/one.1")
			half(f)
		}},
		"answered": {"", `{"pr":5}`, []string{"POST"}, func(f *spoolFixture) {
			f.drop("in/one.req")
			f.pass(published, "out/one.json")
			f.drop("work/one.1")
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newSpool(t)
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
	f := newSpool(t)
	work, err := os.Open(f.r.work)
	if err != nil || syscall.Flock(int(work.Fd()), syscall.LOCK_EX) != nil {
		t.Fatal(err)
	}
	f.pass("", "in/one.req")
	work.Close()
	f.pass(published, "out/one.json")
}

// What hung in the first request may still have the locks, so the second one keeps all its tries.
func TestRunStopsWhenLate(t *testing.T) {
	f := newSpool(t)
	f.r.limit = 1
	f.drop("in/two.req")
	if err := os.Chtimes(f.r.in+"/one.req", noon, noon); err != nil {
		t.Fatal(err)
	}
	f.pass(`{"result":"waits","rule":"time"}`, "work/one.1 work/two.0")
}

func (f *spoolFixture) args(more ...string) []string {
	return append([]string{"run", "-projects", f.p.projects, "-git", f.p.git, "-off", f.p.off, "-key", f.p.app.key, "-state", f.p.ledger.dir, "-api", f.p.app.api,
		"-git-url", f.p.gitURL, "-app", "client", "-installation", "7", "-owner", fmt.Sprint(os.Getuid()), "-clones", f.p.clones, "-words", f.dir + "/words",
		"-in", f.r.in, "-out", f.r.out, "-work", f.r.work}, more...)
}

func TestSpoolCommand(t *testing.T) {
	f := newSpool(t)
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
