package main

import (
	"bytes"
	"crypto/rand"
	"errors"
	"flag"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
)

func command(allowed *regexp.Regexp, args ...string) (int, string) {
	var out bytes.Buffer
	code := run(args, strings.NewReader(""), &out, allowed)
	return code, out.String()
}

func TestDefaultLimits(t *testing.T) {
	flags := flag.NewFlagSet("", flag.ContinueOnError)
	runCommand(flags, nil, nil)
	for name, want := range map[string]string{"per-task": "12", "per-day": "30", "open": "4", "settle": "10m0s", "packs": "20", "max-bytes": "1073741824"} {
		if got := flags.Lookup(name).DefValue; got != want {
			t.Errorf("%s: %s, not %s", name, got, want)
		}
	}
}

func TestTimesFitTogether(t *testing.T) {
	ending, output := shares(defaultGrace)
	if ending <= defaultGrace/2 || ending+2*output > defaultGrace { // A request that hangs takes half, see runner.handle.
		t.Errorf("%s and twice %s of %s", ending, output, defaultGrace)
	}
	if 2*waitDelay >= defaultGrace/2 {
		t.Errorf("git is waited for %s", waitDelay)
	}
	if one, all := wholeLimit("push", time.Minute), wholeLimit("run", time.Minute); one != time.Minute || all != 5*time.Minute {
		t.Errorf("limits: %s, %s", one, all)
	}
}

// A result that nobody got is no success.
func TestResultIsNotWritten(t *testing.T) {
	_, closed := io.Pipe()
	closed.Close()
	if code := run([]string{"setup", "-state", t.TempDir() + "/state"}, nil, closed, https); code != 1 {
		t.Errorf("exit code %d", code)
	}
}

func TestSetupOnce(t *testing.T) {
	l := ledger{dir: t.TempDir() + "/state", perTask: 1, perDay: 1, open: 1}
	if code, out := command(https, "setup", "-state", l.dir); code != 0 || out != "made\n" {
		t.Errorf("%d %s", code, out)
	}
	expect(t, l.attempt("demo", "a", noon), "")
	if code, out := command(https, "setup", "-state", l.dir); code != 1 || out != "refused: state: its folder exists or cannot be made\n" {
		t.Errorf("%d %s", code, out)
	}
	expect(t, l.attempt("demo", "a", noon), "refused: limits: 1 attempts for this task in 24 hours")
}

func TestWrongUse(t *testing.T) {
	dir := t.TempDir()
	fetch := func(url string) []string {
		return []string{"fetch", "-projects", dir + "/none", "-clones", dir, "-git", "/git", "-off", dir + "/off", "-git-url", url, "demo"}
	}
	push := strings.Fields("push -projects /p -clones /c -git /git -off /none/off -key /key -state /state -api https://example.org -git-url https://example.org -app Iv1.a -installation 7")
	check := []string{"check", "-projects", "/p", "-clones", "/c", "-quarantine", "/q", "-git", "/git", "-off", "/none/off", "/request"}
	for want, calls := range map[int][][]string{
		// These get as far as a rule.
		1: {fetch("https://example.org"), check, push},
		2: {
			{}, {"other"}, {"setup"}, {"setup", "-state", "relative"}, {"setup", "-state", dir + "/state", "more"},
			fetch(""), fetch("http://example.org"), fetch("file:///tmp"), fetch("https://user@example.org"), fetch("https://example.org/?x"), fetch("https://example.org/"), fetch("https://example.org")[:11],
			append([]string{"check", "-key", "/key"}, check[1:]...), append([]string{"check", "-git-url", "https://example.org"}, check[1:]...), check[:11],
			push[:19], push[:17], append(push[:19:19], "-installation", "7/8"), append(push[:len(push):len(push)], "-quarantine", "/q"), append(push[:len(push):len(push)], "/request"),
			append(check[:11:11], "request"), append(check[:11:11], "-words", "words", "/request"),
		},
	} {
		for _, args := range calls {
			if code, out := command(https, args...); code != want {
				t.Errorf("%q: %d %s", args, code, out)
			}
		}
	}
}

func TestFetch(t *testing.T) {
	f := newPush(t)
	os.RemoveAll(f.clone)
	most := "1000000"
	fetch := func(want string) {
		t.Helper()
		code, out := command(regexp.MustCompile("^file://"), "fetch", "-projects", f.p.projects, "-clones", f.dir+"/clones", "-git", f.p.git, "-git-url", f.p.gitURL, "-off", f.p.off, "-max-bytes", most, "demo")
		if out != want+"\n" || (code == 0) != (want == "fetched") || code > 1 {
			t.Errorf("got  %d %swant %s", code, out, want)
		}
	}
	main := func(repo, want string) {
		t.Helper()
		if got := f.run(repo, "", "for-each-ref", "--format=%(refname) %(objectname)"); got != "refs/heads/main "+want {
			t.Errorf("the clone has %s, not main at %s", got, want)
		}
	}
	fetch("fetched")
	main(f.clone, f.base)
	if data, err := os.ReadFile(f.dir + "/environment"); err != nil || !regexp.MustCompile(`(?m)^GIT_CONFIG_COUNT='?2'?$`).Match(data) || regexp.MustCompile(`(?m)^GIT_CONFIG_COUNT='?3`).Match(data) {
		t.Errorf("git got a header for a token, or %v", err)
	}
	if result := f.door(); !strings.HasPrefix(result, "passes\n") {
		t.Error(result)
	}

	f.run(f.remote, "", "fetch", "-q", f.agent, f.tip+":refs/heads/main", f.tip+":refs/heads/other")
	fetch("fetched")
	main(f.clone, f.tip)

	const refused = "refused: fetch: main cannot be fetched, is too big, or was rewritten"
	content := make([]byte, 2000000)
	rand.Read(content)
	f.tree = f.treeWith(f.agent, "big", string(content))
	big := f.commit("fix: a big file", f.tip)
	f.run(f.remote, "", "fetch", "-q", f.agent, big+":refs/heads/main")
	left := func(want int) {
		t.Helper()
		if files, _ := filepath.Glob(f.clone + "/objects/pack/tmp_*"); len(files) != want {
			t.Errorf("left: %q, not %d", files, want)
		}
	}
	// What is left of one is gone before the next, or the disk would fill up.
	fetch(refused)
	fetch(refused)
	left(1)
	main(f.clone, f.tip)
	most = "1000000000"
	fetch("fetched")
	left(0)
	main(f.clone, big)

	f.write("clones/demo.git/objects/pack/.tmp-1-pack-x.pack", "")
	fetch("fetched")
	if files, _ := filepath.Glob(f.clone + "/objects/pack/.tmp-*"); len(files) != 0 {
		t.Errorf("left: %q", files)
	}
	for _, path := range []string{f.clone, f.clone + "/objects", f.clone + "/objects/pack"} {
		if err := errors.Join(os.Rename(path, f.dir+"/real"), os.Symlink(f.dir+"/real", path)); err != nil {
			t.Fatal(err)
		}
		fetch("refused: fetch: the clone has something else in place of a folder")
		if err := errors.Join(os.Remove(path), os.Rename(f.dir+"/real", path)); err != nil {
			t.Fatal(err)
		}
	}

	f.run(f.remote, "", "update-ref", "refs/heads/main", f.base)
	fetch(refused)
	os.RemoveAll(f.remote)
	fetch(refused)
	main(f.clone, big)

	f.write("projects.json", "{}")
	fetch("refused: project: it is not on the list")
	f.write("door-off", "")
	fetch("refused: off: the door is switched off")
}
