package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
	"syscall"
	"testing"
	"time"
)

// The runner starts its own program for the check, which is this one in a test.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == "check" {
		main()
	}
	os.Exit(m.Run())
}

type runFixture struct {
	*pushFixture
	r runner
}

func newRun(t *testing.T) *runFixture {
	f := &runFixture{pushFixture: newPush(t)}
	if err := os.Mkdir(f.dir+"/work", 0o755); err != nil {
		t.Fatal(err)
	}
	f.r = runner{
		publisher: &f.p, fetcher: fetcher{f.p.projects, f.dir + "/clones", f.p.git, f.p.gitURL, f.p.off, maxFetch},
		owner: uint(os.Getuid()), words: []string{f.dir + "/words"}, work: f.dir + "/work", limit: time.Minute,
	}
	f.onCheck("")
	f.drop()
	return f
}

// onCheck runs the shell code before the check, which is "$@".
func (f *runFixture) onCheck(code string) {
	f.write("sandbox", "#!/bin/sh\n"+code+"\nexec \"$@\"\n")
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
	if left, err := os.ReadDir(f.r.work); err != nil || len(left) != 0 {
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
		"no child":          {notAsExpected, func(f *runFixture) { f.r.child = []string{"/none"} }},
		"silent":            {notAsExpected, line("")},
		"more than a line":  {notAsExpected, line(`refused: words: a\nb\n`)},
		"odd signs":         {notAsExpected, line(`refused: words: \033[1m\n`)},
		"too much":          {notAsExpected, func(f *runFixture) { f.onCheck("exec yes") }},
		"passes, then fail": {notAsExpected, func(f *runFixture) { f.onCheck(`"$@"; exit 1`) }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newRun(t)
			test.change(f)
			if name == "no place" {
				_, err := f.r.try(f.ctx, f.dir+"/request")
				expect(t, err, test.want)
				return
			}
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
	for _, secret := range []string{"DOOR_TEST", f.p.app.key, f.p.ledger.dir, f.p.app.api, "\n" + f.p.app.id + "\n", "-app", "-installation"} {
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

// A stopped run ends the check together with its git and git's helpers; the helper holds the pipe until it ends.
func TestCheckEnds(t *testing.T) {
	for _, call := range []string{"merge-base", "index-pack"} { // In the clone, in the quarantine.
		t.Run(call, func(t *testing.T) {
			f := newRun(t)
			pipe, never := f.dir+"/pipe", f.dir+"/never"
			if err := errors.Join(syscall.Mkfifo(pipe, 0o600), syscall.Mkfifo(never, 0o600)); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(t.Context())
			f.ctx = ctx
			ended := make(chan struct{})
			go func() {
				file, _ := os.Open(pipe)
				file.Read(make([]byte, 1))
				cancel()
				io.ReadAll(file)
				close(ended)
			}()
			f.onGit(`case "$*" in *" ` + call + ` "*) (exec 3> ` + pipe + "; echo >&3; read x < " + never + ") & read x < " + never + ";; esac")
			f.try("refused: time: it took too long or was stopped")
			select {
			case <-ended:
			case <-time.After(10 * time.Second): // Only when the test fails.
				t.Error("git or its helper goes on")
				if file, err := os.OpenFile(never, os.O_RDWR, 0); err == nil {
					file.Close()
				}
			}
		})
	}
}

func TestRunCommand(t *testing.T) {
	f := newRun(t)
	call := func(file string, child ...string) string {
		code, out := command(regexp.MustCompile("^(file|http)://"), append(append([]string{"run", "-projects", f.p.projects, "-git", f.p.git, "-off", f.p.off,
			"-key", f.p.app.key, "-state", f.p.ledger.dir, "-api", f.p.app.api, "-git-url", f.p.gitURL, "-app", "client", "-installation", "7",
			"-owner", fmt.Sprint(os.Getuid()), "-clones", f.r.fetcher.clones, "-words", f.dir + "/words", "-work", f.r.work}, child...), file)...)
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
