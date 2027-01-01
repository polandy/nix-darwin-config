package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

// The runner starts its own program for the check, which is this one in a test.
func TestMain(m *testing.M) {
	switch append(os.Args, "")[1] {
	case "check":
		main()
	case "run":
		os.Exit(run(os.Args[1:], nil, os.Stdout, local))
	case "swap", "fill":
		survive(os.Args[1], os.Args[2], os.Args[3])
		return
	}
	os.Exit(m.Run())
}

var local = regexp.MustCompile("^(file|http)://")

type runFixture struct {
	*pushFixture
	r      runner
	stderr bytes.Buffer
}

func newRun(t *testing.T) *runFixture {
	f := &runFixture{pushFixture: newPush(t)}
	if err := os.Mkdir(f.dir+"/work", 0o755); err != nil {
		t.Fatal(err)
	}
	f.r = runner{
		publisher: &f.p, fetcher: fetcher{f.p.projects, f.dir + "/clones", f.p.git, f.p.gitURL, f.p.off, maxFetch},
		owner: uint(os.Getuid()), words: []string{f.dir + "/words"}, work: f.dir + "/work", limit: time.Minute, grace: time.Minute, stderr: &f.stderr,
	}
	f.onCheck("")
	f.drop()
	return f
}

// onCheck runs the shell code before the check, which is "$@".
func (f *runFixture) onCheck(code string) {
	f.write("sandbox", scriptHead+code+"\nexec \"$@\"\n")
	if err := os.Chmod(f.dir+"/sandbox", 0o755); err != nil {
		f.Fatal(err)
	}
	f.r.child = []string{f.dir + "/sandbox", os.Args[0]}
}

func (f *runFixture) drop() {
	line, _ := json.Marshal(f.req)
	f.write("request", string(line)+"\n"+string(f.bundle))
}

// try also looks at what is left of the quarantine, and whether the commit went out.
func (f *runFixture) try(want string) {
	f.Helper()
	number, err := f.r.try(f.ctx, f.dir+"/request")
	expect(f.T, err, want)
	f.expectBranch(map[bool]string{true: f.tip}[want == ""])
	if (number == 5) != (want == "") {
		f.Errorf("PR %d", number)
	}
	if f.stderr.Len() != 0 {
		f.Errorf("standard error: %s", &f.stderr)
	}
	if left, err := os.ReadDir(f.dir + "/work"); err != nil || len(left) != 0 {
		f.Errorf("left: %v, %v", left, err)
	}
}

const notAsExpected = "refused: check: it did not end as it should, or the request has changed meanwhile"

func TestRunIsRefused(t *testing.T) {
	line := func(text string) func(*runFixture) {
		return func(f *runFixture) { f.onCheck("printf '" + text + "'; exit 1") }
	}
	for name, test := range map[string]struct {
		want   string
		change func(f *runFixture)
	}{
		"owner":      {"refused: file: it has the wrong owner", func(f *runFixture) { f.r.owner++ }},
		"first line": {"refused: file: its first line has more than 32768 bytes or no end", func(f *runFixture) { f.write("request", "x") }},
		"no main":    {"refused: fetch: main cannot be fetched, is too big, or was rewritten", func(f *runFixture) { f.r.fetcher.gitURL += "/none" }},
		"old main": {"refused: base: protected files of main have changed since the branch started; it must start at a newer main", func(f *runFixture) {
			tree := f.treeOf(f.remote, f.base, entry{"100644", ".github/workflows/ci.yml", "new\n"})
			f.run(f.remote, "", "update-ref", "refs/heads/main", f.object(f.remote, "commit", "tree "+tree+"\nparent "+f.base+"\nauthor "+who+"\ncommitter "+who+"\n\nx\n"))
		}},
		"rule":              {"refused: words: the body contains a private word", func(f *runFixture) { f.req["body"] = "At home.example"; f.drop() }},
		"off":               {"refused: off: the door is switched off", func(f *runFixture) { f.onCheck(": > " + f.p.off) }},
		"no place":          {"refused: run: the quarantine has no place", func(f *runFixture) { f.r.work += "/none" }},
		"long rule":         {notAsExpected, line("refused: " + strings.Repeat("a", 21) + `: x\n`)},
		"no child":          {notAsExpected, func(f *runFixture) { f.r.child = []string{"/none"} }},
		"silent":            {notAsExpected, line("")},
		"more than a line":  {notAsExpected, line(`refused: words: a\nb\n`)},
		"odd signs":         {notAsExpected, line(`refused: words: \033[1m\n`)},
		"long line":         {notAsExpected, line("refused: words: " + strings.Repeat("a", 1001) + `\n`)},
		"too much":          {notAsExpected, func(f *runFixture) { f.onCheck("exec yes") }},
		"passes, then fail": {notAsExpected, func(f *runFixture) { f.onCheck(`"$@"; exit 1`) }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			test.change(f)
			f.try(test.want)
		})
	}
}

func TestCheckKnowsNoSecret(t *testing.T) {
	t.Setenv("DOOR_TEST", "inherited")
	f := newRun(t)
	f.onCheck(`{ set; printf '%s\n' "$@"; } > ` + f.dir + "/seen")
	f.try("")
	data, err := os.ReadFile(f.dir + "/seen")
	if err != nil || !strings.Contains(string(data), "\n-timeout\n1m0s\n") {
		t.Fatalf("%v: %s", err, data)
	}
	for _, secret := range []string{"DOOR_TEST", f.p.app.key, f.p.ledger.dir, f.p.app.api, "\n" + f.p.app.id + "\n", "\n-app\n", "\n-installation\n"} {
		if strings.Contains(string(data), secret) {
			t.Errorf("the check can see %q", secret)
		}
	}
}

// Its owner still has the request open and writes while it is read, or the check itself was taken over.
func TestRequestIsChanged(t *testing.T) {
	const last = "for last; do :; done; "
	for name, test := range map[string]struct{ code, want string }{
		"before the check": {last + `printf x > "$last"`, "refused: file: its first line has more than 32768 bytes or no end"},
		"after the check":  {`"$@"; ` + last + `printf x > "$last"; exit`, ""},
		"title":            {last + `sed 's/correct the text/say more/' "$last" > "$last.new"; cat "$last.new" > "$last"`, notAsExpected},
		"body":             {`"$@" | sed 's/What changed/Something else/'; exit`, notAsExpected},
		"quarantine":       {`"$@" | sed 's/quarantine"}/other"}/'; exit`, notAsExpected},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			f.onCheck(test.code)
			f.try(test.want)
		})
	}
}

// The check adds a program to git's configuration, another store, and a forged graph by which the commit has a second parent there.
func TestOnlyThePackCounts(t *testing.T) {
	for _, later := range []string{":", "mv quarantine gone"} { // While git is at work for the push.
		t.Run(later, func(t *testing.T) { testOnlyThePackCounts(t, later) })
	}
}

func testOnlyThePackCounts(t *testing.T, later string) {
	f := newRun(t)
	foreign := f.object(f.agent, "commit", "tree "+f.treeWith(f.agent, "private", "private\n")+"\nauthor "+who+"\ncommitter "+who+"\n\nprivate\n")
	f.run(f.agent, f.base+"\n"+f.tip+"\n"+foreign+"\n", "commit-graph", "write", "--stdin-commits")
	file := f.agent + "/objects/info/commit-graph"
	graph, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	chunk := map[string][]byte{}
	for i := range int(graph[6]) {
		at := graph[8+12*i:]
		chunk[string(at[:4])] = graph[binary.BigEndian.Uint64(at[4:]):]
	}
	position := func(hash string) int {
		raw, _ := hex.DecodeString(hash)
		return bytes.Index(chunk["OIDL"], raw) / 20
	}
	binary.BigEndian.PutUint32(chunk["CDAT"][36*position(f.tip)+24:], uint32(position(foreign))) // The second parent.
	if err := errors.Join(os.Chmod(file, 0o600), os.WriteFile(file, graph, 0o600)); err != nil {
		t.Fatal(err)
	}
	f.write("ext", scriptHead+": > "+f.dir+"/started\n")
	os.Chmod(f.dir+"/ext", 0o755)
	f.write("config", "[protocol \"ext\"]\nallow = always\n[url \"ext::"+f.dir+"/ext \"]\ninsteadOf = file://\n")
	f.onCheck(`"$@"; cd ` + f.r.work + "/check-*/quarantine/objects/info; echo " + f.agent + "/objects >> alternates; cp " + file + " .; cat " + f.dir + "/config >> ../../config; exit")
	f.onGit(`case "$*" in *ls-remote*) cd ` + f.r.work + "/check-*; cp quarantine/config quarantine/objects/info/commit-graph " + f.dir + "/planted; " + later + "; cd /;; esac")
	os.Mkdir(f.dir+"/planted", 0o755)
	f.try("")
	if got := f.run(f.remote, foreign, "cat-file", "--batch-check"); got != foreign+" missing" {
		t.Errorf("sent: %s", got)
	}
	if _, err := os.Stat(f.dir + "/started"); err == nil {
		t.Error("the push started a program of the check")
	}
	planted, _ := os.ReadFile(f.dir + "/planted/config")
	if _, err := os.Stat(f.dir + "/planted/commit-graph"); err != nil || !bytes.Contains(planted, []byte("ext::")) {
		t.Errorf("nothing was planted: %v", err)
	}
}

func TestPackIsRefused(t *testing.T) {
	const gone = "refused: result: its quarantine is gone or does not have the commit"
	for name, test := range map[string]struct{ code, want string }{
		"none":                      {"rm -f *.pack", gone},
		"two":                       {"cp *.pack more.pack", gone},
		"folder":                    {"rm -f *.pack; mkdir a.pack", gone},
		"pipe":                      {"rm -f *.pack; mkfifo a.pack", gone},
		"outside":                   {"cd ..; mv pack ../../pack; ln -s ../../pack pack", gone},
		"pipe for the folder":       {"cd ..; rm -rf pack; mkfifo pack", gone},
		"pipe for objects":          {"cd ../..; rm -rf objects; mkfifo objects", gone},
		"pipe for the quarantine":   {"cd ../../..; mv quarantine old; mkfifo quarantine", gone},
		"pipe for the folder above": {`cd ../../..; d=$PWD; cd ..; mv "$d" ../old; mkfifo "$d"`, gone},
		"too big":                   {"rm -f *.pack; dd if=/dev/zero of=a.pack bs=1 count=0 seek=67108865 2> /dev/null", gone},
		"broken":                    {"rm -f *.pack; echo x > a.pack", "refused: pack: git index-pack --strict does not accept it"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			f.onCheck(`"$@"; cd ` + f.r.work + "/check-*/quarantine/objects/pack; " + test.code + "; exit")
			f.try(test.want)
		})
	}
}

// What a killed push left is removed, but only in a folder that has the state.
func TestPushLeftover(t *testing.T) {
	f := newPush(t)
	left := f.p.ledger.dir + "/push"
	if err := errors.Join(os.Mkdir(left, 0o700), os.WriteFile(left+"/file", nil, 0o600), os.Rename(f.p.ledger.file(), f.dir+"/state")); err != nil {
		t.Fatal(err)
	}
	expect(t, f.push(), "refused: state: it is missing or cannot be read")
	if _, err := os.Stat(left + "/file"); err != nil {
		t.Error(err)
	}
	if err := os.Rename(f.dir+"/state", f.p.ledger.file()); err != nil {
		t.Fatal(err)
	}
	expect(t, f.push(), "")
	if _, err := os.Stat(left); err == nil {
		t.Error("the push left its repository")
	}
}

func TestQuarantineStays(t *testing.T) {
	f := newRun(t)
	f.onCheck("chmod 555 " + f.r.work)
	t.Cleanup(func() { os.Chmod(f.r.work, 0o755) })
	number, err := f.r.try(f.ctx, f.dir+"/request")
	expect(t, err, "")
	if number != 5 || f.stderr.String() != "agent-door run: the quarantine cannot be removed\n" {
		t.Errorf("PR %d, %s", number, &f.stderr)
	}
}

// waits returns shell code for a process that waits with a helper, and a way to see that both have ended: they hold the pipe until then.
func (f *runFixture) waits(started func()) (code string, ended func()) {
	pipe, never := f.dir+"/pipe", f.dir+"/never"
	if err := errors.Join(syscall.Mkfifo(pipe, 0o600), syscall.Mkfifo(never, 0o600)); err != nil {
		f.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		file, _ := os.Open(pipe)
		file.Read(make([]byte, 1))
		started()
		io.ReadAll(file)
		close(done)
	}()
	return "(exec 3> " + pipe + " > /dev/null; echo >&3; read x < " + never + ") &", func() {
		f.Helper()
		select {
		case <-done:
		case <-time.After(10 * time.Second): // Only when the test fails.
			f.Error("git or a helper goes on")
			if file, err := os.OpenFile(never, os.O_RDWR, 0); err == nil {
				file.Close()
			}
		}
	}
}

func TestCheckEnds(t *testing.T) {
	for _, call := range []string{"merge-base", "index-pack"} { // In the clone, in the quarantine.
		t.Run(call, func(t *testing.T) {
			f := newRun(t)
			ctx, cancel := context.WithCancel(t.Context())
			f.ctx = ctx
			code, ended := f.waits(cancel)
			f.onGit(`case "$*" in *" ` + call + ` "*) ` + code + " read x < " + f.dir + "/never;; esac")
			f.try("refused: time: it took too long or was stopped")
			ended()
		})
	}
	t.Run("leftover", func(t *testing.T) {
		f := newRun(t)
		started := make(chan struct{})
		code, ended := f.waits(func() { close(started) })
		f.onCheck(code)
		f.try("")
		<-started
		ended()
	})
}

// survive is a process of the check that has left its group: it exchanges the pack for a pipe and back, or fills the quarantine, until the test ends.
func survive(how, quarantine, dir string) {
	syscall.Setsid()
	alive, _ := os.OpenFile(dir+"/alive", os.O_WRONLY, 0) // Until it ends.
	defer alive.Close()
	packs, _ := filepath.Glob(quarantine + "/objects/pack/*.pack")
	syscall.Mkfifo(dir+"/pipe", 0o600)
	os.Link(packs[0], dir+"/real")
	os.WriteFile(dir+"/ready", []byte("\n"), 0)
	os.Mkdir(quarantine+"/fill", 0o700)
	var group sync.WaitGroup
	for worker := range 8 {
		group.Go(func() {
			next := fmt.Sprintf("%s/next%d", dir, worker)
			for i := 0; ; i++ {
				if _, err := os.Stat(dir + "/go"); err != nil {
					return
				}
				if how == "fill" {
					os.WriteFile(fmt.Sprintf("%s/fill/%d-%d", quarantine, worker, i%1000), nil, 0o600) // The same names again, or the disk runs out of inodes.
				} else {
					os.Link(dir+[]string{"/pipe", "/real"}[i%2], next)
					os.Rename(next, packs[0])
					os.Remove(next) // Rename does nothing for two names of one file.
				}
			}
		})
	}
	group.Wait()
}

func TestSurvivors(t *testing.T) {
	for how, want := range map[string]string{"fill": "^PR 5\n$", "swap": "^(PR 5|refused: result: .*)\n$"} {
		t.Run(how, func(t *testing.T) {
			f := newRun(t)
			f.write("go", "")
			if err := errors.Join(syscall.Mkfifo(f.dir+"/ready", 0o600), syscall.Mkfifo(f.dir+"/alive", 0o600)); err != nil {
				t.Fatal(err)
			}
			alive, err := os.OpenFile(f.dir+"/alive", os.O_RDONLY|syscall.O_NONBLOCK, 0)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				os.Remove(f.dir + "/go")
				io.ReadAll(alive)
				alive.Close()
			})
			f.onCheck(`"$@" || exit; ` + os.Args[0] + " " + how + " " + f.r.work + "/check-*/quarantine " + f.dir + " > /dev/null & read x < " + f.dir + "/ready; exit 0")
			out, _ := exec.Command(os.Args[0], f.args(f.dir+"/request", "-timeout", "30s", "-grace", "200ms", "-child", f.dir+"/sandbox")...).Output()
			if !regexp.MustCompile(want).Match(out) {
				t.Errorf("%s", out)
			}
		})
	}
}

func (f *runFixture) args(file string, more ...string) []string {
	return append(append([]string{"run", "-projects", f.p.projects, "-git", f.p.git, "-off", f.p.off,
		"-key", f.p.app.key, "-state", f.p.ledger.dir, "-api", f.p.app.api, "-git-url", f.p.gitURL, "-app", "client", "-installation", "7",
		"-owner", fmt.Sprint(os.Getuid()), "-clones", f.p.clones, "-words", f.dir + "/words", "-work", f.r.work}, more...), file)
}

func TestRunCommand(t *testing.T) {
	f := newRun(t)
	call := func(file string, child ...string) string {
		code, out := command(local, f.args(file, child...)...)
		return fmt.Sprintf("%d %s", code, out)
	}
	// Never without a sandbox.
	for _, got := range []string{call(f.dir + "/request"), call(f.dir+"/request", "-child", "sh"), call("request", "-child", "/bin/sh")} {
		if got != "2 " {
			t.Error(got)
		}
	}
	if got := call(f.dir+"/request", "-child", "/bin/sh", "-child", f.dir+"/sandbox"); got != "0 PR 5\n" {
		t.Error(got)
	}
	f.expectBranch(f.tip)
}
