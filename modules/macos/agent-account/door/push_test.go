package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

const (
	secret = "ghs_1_secret.token"
	ref    = "refs/heads/agent/kind-panda"
	grant  = `{"token":"` + secret + `","permissions":{"contents":"write","pull_requests":"write","metadata":"read"},"repositories":[{"full_name":"owner/demo"}]}`
)

var testKey = sync.OnceValue(func() *rsa.PrivateKey {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	return key
})

// pushFixture is a request that passed the checks, a fake GitHub API, and a bare repository as GitHub's git.
type pushFixture struct {
	*fixture
	p      publisher
	remote string
	ctx    context.Context
	answer http.HandlerFunc                              // For the token.
	fault  func(http.ResponseWriter, *http.Request) bool // For the PRs; true: it has answered.
	pulls  map[string]string                             // JSON, by the head that is asked for.
	log    []string                                      // What was written to PRs.
	number int
}

const ours = "owner:agent/kind-panda"

func pullJSON(number int, task, state, base string) string {
	return fmt.Sprintf(`{"number":%d,"state":%q,"head":{"ref":"agent/%s","repo":{"full_name":"owner/demo"}},"base":{"ref":%q}}`, number, state, task, base)
}

// pullAPI has one PR at most for each head.
func (f *pushFixture) pullAPI(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	query := r.URL.Query()
	call := r.Method + " " + r.URL.Path
	if r.Header.Get("Authorization") != "Bearer "+secret {
		f.Errorf("%s without the token", call)
	}
	switch {
	case call == "GET /repos/owner/demo/pulls" && query.Get("state") == "all":
		fmt.Fprintf(w, "[%s]", f.pulls[query.Get("head")])
		return
	case call == "POST /repos/owner/demo/pulls" && f.pulls[ours] == "":
		f.pulls[ours] = pullJSON(5, "kind-panda", "open", "main")
		w.WriteHeader(201)
	case call != "PATCH /repos/owner/demo/pulls/5":
		f.Errorf("unexpected: %s", call)
		w.WriteHeader(422)
	}
	f.log = append(f.log, r.Method+" "+string(body))
	io.WriteString(w, f.pulls[ours])
}

func newPush(t *testing.T) *pushFixture {
	f := &pushFixture{fixture: newFixture(t), ctx: t.Context(), pulls: map[string]string{}}
	f.remote = f.dir + "/github/owner/demo.git"
	f.run("", "", "clone", "-q", "--bare", f.clone, f.remote)
	f.answer = func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(201); io.WriteString(w, grant) }
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/app/installations/7/access_tokens" {
			f.answer(w, r)
		} else if f.fault == nil || !f.fault(w, r) {
			f.pullAPI(w, r)
		}
	}))
	t.Cleanup(server.Close)
	f.write("key.pem", string(pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(testKey())})))
	if err := os.Chmod(f.dir+"/key.pem", 0o600); err != nil {
		t.Fatal(err)
	}
	f.p = publisher{
		ledger: newLedger(t), app: app{server.URL, "client", "7", f.dir + "/key.pem", os.Getuid()}, now: func() time.Time { return noon },
		projects: f.dir + "/projects.json", clones: f.dir + "/clones", off: f.dir + "/door-off", gitURL: "file://" + f.dir + "/github",
	}
	f.onGit("")
	return f
}

// Git and the check get an environment without PATH.
var scriptHead = "#!/bin/sh\nPATH='" + os.Getenv("PATH") + "'\n"

// onGit logs git's arguments and environment, and runs the shell code before each call.
func (f *pushFixture) onGit(code string) {
	f.p.git = f.dir + "/git"
	f.write("git", scriptHead+"printf '%s\\n' \"$@\" >> "+f.dir+"/arguments\nset >> "+f.dir+"/environment\n"+code+"\nexec "+f.git+" \"$@\"\n")
	if err := os.Chmod(f.p.git, 0o755); err != nil {
		f.Fatal(err)
	}
}

// push checks the offered commit in a new quarantine and pushes it.
func (f *pushFixture) push() error {
	f.Helper()
	os.RemoveAll(f.dir + "/quarantine")
	os.Remove(f.dir + "/request")
	f.file = nil
	if result := f.door(); !strings.HasPrefix(result, "passes\n") {
		f.Fatal(result)
	}
	return f.publish(f.tip)
}

func (f *pushFixture) publish(commit string) (err error) {
	f.number, err = f.p.push(f.ctx, result{request{"demo", "kind-panda", commit, "fix: a title", "A text."}, f.dir + "/quarantine"})
	return err
}

func (f *pushFixture) expectLog(want ...string) {
	f.Helper()
	if !slices.Equal(f.log, want) {
		f.Errorf("PRs: got %q, want %q", f.log, want)
	}
}

const (
	created = `POST {"base":"main","body":"A text.","head":"agent/kind-panda","title":"fix: a title"}`
	updated = `PATCH {"body":"A text.","title":"fix: a title"}`
)

func (f *pushFixture) expectBranch(want string) {
	f.Helper()
	if got := f.run(f.remote, "", "for-each-ref", "--format=%(objectname)", ref); got != want {
		f.Errorf("the branch is at %q, not %q", got, want)
	}
}

func TestPushTwice(t *testing.T) {
	f := newPush(t)
	expect(t, f.push(), "")
	expect(t, f.publish(""), "refused: branch: the commit is not a hash")
	f.expectBranch(f.tip)
	f.offer(f.commit("fix: other text", f.base))
	expect(t, f.push(), "")
	f.expectBranch(f.tip)
	f.expectLog(created, updated)
	if f.number != 5 {
		t.Errorf("PR %d", f.number)
	}
}

func TestPullIsRefused(t *testing.T) {
	const wrong = "refused: github: it did not answer with the PR"
	// reply answers one method with this text.
	reply := func(method string, status int, text string) func(*pushFixture) {
		return func(f *pushFixture) {
			f.fault = func(w http.ResponseWriter, r *http.Request) bool {
				if r.Method == method {
					w.WriteHeader(status)
					io.WriteString(w, text)
				}
				return r.Method == method
			}
		}
	}
	has := func(text string) func(*pushFixture) { return func(f *pushFixture) { f.pulls[ours] = text } }
	open := pullJSON(5, "kind-panda", "open", "main")
	for name, test := range map[string]struct {
		want   string
		pushed bool
		change func(f *pushFixture)
	}{
		"closed":             {errClosed.Error(), false, has(pullJSON(5, "kind-panda", "closed", "main"))},
		"closed and open":    {errClosed.Error(), false, has(open + "," + pullJSON(4, "kind-panda", "closed", "main"))},
		"other base":         {"refused: pr: there is one into another branch than main", false, has(pullJSON(5, "kind-panda", "open", "next"))},
		"two open":           {"refused: pr: there is one into another branch than main", false, has(open + "," + pullJSON(6, "kind-panda", "open", "next"))},
		"no state":           {wrong + "s of this task", false, has(strings.Replace(open, "state", "more", 1))},
		"full page":          {"refused: github: this task may have more PRs than it lists at once", false, has(strings.Repeat(open+",", 99) + open)},
		"filter ignored":     {wrong + "s of this task", false, has(pullJSON(5, "other", "open", "main"))},
		"other repository":   {wrong + "s of this task", false, has(strings.Replace(open, "owner/demo", "else/demo", 1))},
		"no list":            {wrong + "s of this task", false, reply("GET", 200, "null")},
		"list 502":           {"refused: github: it answered 502, not 200", false, reply("GET", 502, "[]")},
		"create 502":         {"refused: github: it answered 502, not 201", true, reply("POST", 502, open)},
		"create, other PR":   {wrong + " of this task", true, reply("POST", 201, pullJSON(5, "other", "open", "main"))},
		"create, no state":   {wrong + " of this task", true, reply("POST", 201, strings.Replace(open, "state", "more", 1))},
		"create, other base": {wrong + " of this task", true, reply("POST", 201, pullJSON(5, "kind-panda", "open", "next"))},
		"update, other number": {wrong + " of this task", true, func(f *pushFixture) {
			has(open)(f)
			reply("PATCH", 200, pullJSON(6, "kind-panda", "open", "main"))(f)
		}},
		"closed since": {errClosed.Error(), true, func(f *pushFixture) {
			has(open)(f)
			reply("PATCH", 200, pullJSON(5, "kind-panda", "closed", "main"))(f)
		}},
		"off after the push": {"refused: off: the door is switched off", true, func(f *pushFixture) { f.onGit(`case "$*" in *" push "*) : > ` + f.p.off + ";; esac") }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newPush(t)
			test.change(f)
			expect(t, f.p.ledger.take("demo/kind-panda", noon, nil), "")
			expect(t, f.push(), test.want)
			f.expectBranch(map[bool]string{true: f.tip}[test.pushed])
			f.expectLog()
			if name == "closed" {
				expectOpen(t, f.p.ledger)
			} else {
				expectOpen(t, f.p.ledger, "demo/kind-panda")
			}
		})
	}
}

// All places are taken. GitHub is asked about each task that has one, and only a clear answer frees it.
func TestPlaceIsFreed(t *testing.T) {
	const full = "refused: limits: 4 tasks have an open PR, or may have one"
	for name, test := range map[string]struct {
		key, pulls, want string
		status           int // Of the answer about the PRs.
		token            string
	}{
		"closed":          {"demo/a", pullJSON(1, "a", "closed", "main"), "", 200, grant},
		"none":            {"demo/a", "", "", 200, grant},
		"other project":   {"second/a", "", "", 200, strings.Replace(grant, "owner/demo", "owner/second", 1)},
		"open":            {"demo/a", pullJSON(1, "a", "open", "main"), full, 200, grant},
		"one of two open": {"demo/a", pullJSON(1, "a", "closed", "main") + "," + pullJSON(2, "a", "open", "next"), full, 200, grant},
		"no state":        {"demo/a", strings.Replace(pullJSON(1, "a", "closed", "main"), "state", "more", 1), full, 200, grant},
		"error":           {"demo/a", "", full, 502, grant},
		"no token":        {"demo/a", "", full, 200, "{}"},
		"unknown project": {"gone/a", "", full, 200, grant},
		"time":            {"demo/a", "", "refused: time: it took too long or was stopped", 0, grant},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newPush(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			f.ctx = ctx
			f.write("projects.json", `{"demo": "owner/demo", "second": "owner/second"}`)
			held := []string{test.key, "demo/b", "demo/c", "demo/d"}
			for _, key := range held {
				expect(t, f.p.ledger.take(key, noon, nil), "")
			}
			for _, task := range []string{"b", "c", "d"} {
				f.pulls["owner:agent/"+task] = pullJSON(2, task, "open", "main")
			}
			tokens := 0
			f.answer = func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(201)
				if tokens++; tokens == 2 { // The first is for the push, the second for the first place.
					io.WriteString(w, test.token)
				} else {
					io.WriteString(w, grant)
				}
			}
			f.fault = func(w http.ResponseWriter, r *http.Request) bool {
				if r.URL.Query().Get("head") != "owner:agent/a" {
					return false
				}
				if test.status == 0 {
					cancel()
					return true
				}
				w.WriteHeader(test.status)
				fmt.Fprintf(w, "[%s]", test.pulls)
				return true
			}
			expect(t, f.push(), test.want)
			if test.want == "" {
				held = append(held[1:], "demo/kind-panda")
				f.expectLog(created)
			} else {
				f.expectBranch("")
			}
			expectOpen(t, f.p.ledger, held...)
		})
	}
}

// While all places are taken, GitHub is asked once in ten minutes, not for every request.
func TestFullIsRemembered(t *testing.T) {
	f := newPush(t)
	for _, task := range []string{"a", "b", "c", "d"} {
		expect(t, f.p.ledger.take("demo/"+task, noon, nil), "")
		f.pulls["owner:agent/"+task] = pullJSON(2, task, "open", "main")
	}
	calls, answer, now := 0, f.answer, noon
	f.answer = func(w http.ResponseWriter, r *http.Request) { calls++; answer(w, r) }
	f.fault = func(http.ResponseWriter, *http.Request) bool { calls++; return false }
	f.p.now = func() time.Time { return now }
	for i, want := range []int{10, 10, 20, 30} {
		now = noon.Add([]time.Duration{0, 10*time.Minute - time.Second, 10 * time.Minute, 0}[i]) // Back at last: a time in the future counts for nothing.
		expect(t, f.push(), "refused: limits: 4 tasks have an open PR, or may have one")
		if calls != want {
			t.Errorf("%d: %d calls, not %d", i, calls, want)
		}
	}
	f.pulls["owner:agent/a"] = ""
	ctx, cancel := context.WithCancel(t.Context())
	now, f.ctx = noon.Add(time.Hour), ctx
	f.fault = func(_ http.ResponseWriter, r *http.Request) bool {
		if r.URL.Query().Get("head") != ours { // The question about the places.
			cancel()
		}
		return false
	}
	expect(t, f.push(), "refused: time: it took too long or was stopped")
	f.ctx, f.fault = t.Context(), nil
	expect(t, f.push(), "")
}

// The PR is not made, or made without the door hearing of it: the next run does only what is missing.
func TestPullAfterCrash(t *testing.T) {
	for name, want := range map[string][]string{"not made": {created}, "made": {created, updated}} {
		t.Run(name, func(t *testing.T) {
			f := newPush(t)
			f.fault = func(w http.ResponseWriter, r *http.Request) bool {
				if r.Method != "POST" {
					return false
				}
				if name == "made" {
					f.pullAPI(httptest.NewRecorder(), r)
				}
				w.WriteHeader(201)
				return true
			}
			expect(t, f.push(), "refused: github: its answer cannot be read")
			f.fault = nil
			f.onGit(`case "$*" in *" push "*) echo twice > ` + f.dir + "/twice;; esac")
			expect(t, f.push(), "")
			f.expectLog(want...)
			if _, err := os.Stat(f.dir + "/twice"); err == nil {
				t.Error("the commit was pushed again")
			}
		})
	}
}

// command runs the push as its command, and returns the exit code and the output.
func (f *pushFixture) command(in io.Reader, more ...string) string {
	var out bytes.Buffer
	code := run(append([]string{"push", "-projects", f.p.projects, "-clones", f.p.clones, "-git", f.p.git, "-off", f.p.off, "-key", f.p.app.key, "-state", f.p.ledger.dir,
		"-api", f.p.app.api, "-git-url", f.p.gitURL, "-app", "client", "-installation", "7"}, more...), in, &out, regexp.MustCompile("^(file|http)://"))
	return fmt.Sprintf("%d %s", code, &out)
}

// The push knows only what the check has printed: a request changed since counts for nothing, and a quarantine without the commit is refused.
func TestPushCommand(t *testing.T) {
	f := newPush(t)
	push := func(result string) string { return f.command(strings.NewReader(result)) }
	passed := strings.NewReplacer("TIP", f.tip, "DIR", f.dir).Replace(f.door())
	first := f.tip
	f.offer(f.commit("fix: other text", f.base))
	f.req["title"], f.file = "fix: changed since", nil
	os.Remove(f.dir + "/request")
	f.write("request", "changed")
	if got := push(passed); got != "0 PR 5\n" {
		t.Error(got)
	}
	f.expectBranch(first)
	f.expectLog(`POST {"base":"main","body":"What changed.\n\n---\nCommits: 1, files: 1, changed lines: 2.\n\nExisting tests changed: none\n","head":"agent/kind-panda","title":"fix(demo): correct the text"}`)

	os.Remove(f.dir + "/request")
	os.RemoveAll(f.dir + "/quarantine")
	if got := f.door(); !strings.HasPrefix(got, "passes\n") {
		t.Fatal(got)
	}
	if got := push(passed); got != "1 refused: result: its quarantine is gone or does not have the commit\n" {
		t.Error(got)
	}
	_, line, _ := strings.Cut(passed, "\n")
	for _, bad := range []string{"", line, "refused: off: x\n" + line, passed + "{}", strings.Replace(passed, `"quarantine"`, `"more"`, 1), strings.Replace(passed, f.dir, "relative", 1), passed + strings.Repeat(" ", maxResult)} {
		if got := push(bad); got != "1 refused: result: it is not that of a check that passed\n" {
			t.Errorf("%.60q: %s", bad, got)
		}
	}
}

func TestPushCommandEnds(t *testing.T) {
	const want = "1 refused: time: it took too long or was stopped\n"
	f := newPush(t)
	silent, _ := io.Pipe()
	if got := f.command(silent, "-timeout", "1ms", "-grace", "1ms"); got != want {
		t.Errorf("without input: %s", got)
	}
	// A signal to the door alone ends git, which waits for a writer that never comes.
	if err := syscall.Mkfifo(f.dir+"/never", 0o600); err != nil {
		t.Fatal(err)
	}
	passed := strings.NewReplacer("TIP", f.tip, "DIR", f.dir).Replace(f.door())
	for _, signal := range []string{"TERM", "INT", "HUP", "QUIT"} {
		f.onGit("kill -" + signal + " $PPID; read x < " + f.dir + "/never")
		if got := f.command(strings.NewReader(passed)); got != want {
			t.Errorf("%s: %s", signal, got)
		}
	}
}

func TestTokenRequest(t *testing.T) {
	f := newPush(t)
	f.answer = func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if got, want := r.Method+" "+r.URL.Path+" "+string(body), `POST /app/installations/7/access_tokens {"permissions":{"contents":"write","pull_requests":"write"},"repositories":["demo"]}`; got != want {
			t.Errorf("got  %s\nwant %s", got, want)
		}
		parts := strings.Split(strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer "), ".")
		claims, _ := base64.RawURLEncoding.DecodeString(parts[1])
		signature, _ := base64.RawURLEncoding.DecodeString(parts[2])
		hash := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
		if err := rsa.VerifyPKCS1v15(&testKey().PublicKey, crypto.SHA256, hash[:], signature); err != nil || string(claims) != fmt.Sprintf(`{"iat":%d,"exp":%d,"iss":"client"}`, noon.Unix()-60, noon.Unix()+480) {
			t.Errorf("claims %s, %v", claims, err)
		}
		w.WriteHeader(201)
		io.WriteString(w, grant)
	}
	expect(t, f.push(), "")
}

func TestTokenStaysHidden(t *testing.T) {
	f := newPush(t)
	f.onGit("cat " + f.p.ledger.dir + "/push/config >> " + f.dir + "/config 2> /dev/null")
	expect(t, f.push(), "")
	header := base64.StdEncoding.EncodeToString([]byte("x-access-token:" + secret))
	for name, want := range map[string]bool{f.dir + "/environment": true, f.dir + "/arguments": false, f.p.ledger.file(): false, f.dir + "/config": false} {
		data, err := os.ReadFile(name)
		if err != nil || bytes.Contains(data, []byte(header)) != want || bytes.Contains(data, []byte("http."+f.p.gitURL+".extraHeader")) != want || bytes.Contains(data, []byte(secret)) {
			t.Errorf("%s: %v, or the token is there: not %v", name, err, want)
		}
	}
}

func TestTokenGoesToOneHost(t *testing.T) {
	f := newPush(t)
	elsewhere := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("the redirect was followed") }))
	defer elsewhere.Close()
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if user, password, _ := r.BasicAuth(); user != "x-access-token" || password != secret {
			t.Errorf("%s as %q", r.URL, user)
		}
		http.Redirect(w, r, elsewhere.URL+r.URL.String(), http.StatusFound)
	}))
	defer server.Close()
	f.p.gitURL = server.URL
	expect(t, f.push(), "refused: github: it cannot be asked for the branch")
	if requests.Load() == 0 {
		t.Error("git asked nobody")
	}
}

// The limit is hit while the API or git is at work: git and a helper wait for a writer that never comes, and the helper holds the pipe until it ends.
func TestTimeIsNamed(t *testing.T) {
	const want = "refused: time: it took too long or was stopped"
	for _, call := range []string{"cat-file", "ls-remote", "push"} {
		t.Run(call, func(t *testing.T) {
			f := newPush(t)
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
			expect(t, f.push(), want)
			data, _ := os.ReadFile(f.dir + "/arguments")
			if last := data[max(0, bytes.LastIndex(data, []byte("--git-dir="))):]; !bytes.Contains(last, []byte("\n"+call+"\n")) {
				t.Errorf("it stopped at %s", last)
			}
			select {
			case <-ended:
			case <-time.After(10 * time.Second): // Only when the test fails.
				t.Error("git's helper goes on")
				if file, err := os.OpenFile(never, os.O_RDWR, 0); err == nil {
					file.Close()
				}
			}
		})
	}
	t.Run("API", func(t *testing.T) {
		f := newPush(t)
		ctx, cancel := context.WithCancel(t.Context())
		f.ctx = ctx
		f.answer = func(http.ResponseWriter, *http.Request) { cancel() }
		expect(t, f.push(), want)
	})
	t.Run("API, half an answer", func(t *testing.T) {
		f := newPush(t)
		ctx, cancel := context.WithCancel(t.Context())
		f.ctx = ctx
		f.answer = func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(201)
			io.WriteString(w, grant[:50])
			http.NewResponseController(w).Flush()
			cancel()
		}
		expect(t, f.push(), want)
	})
}

func TestPushIsRefused(t *testing.T) {
	const (
		token = "refused: token: GitHub gave one with other rights, or for another repository"
		off   = "refused: off: the door is switched off"
	)
	reply := func(status int, text string) func(f *pushFixture) {
		return func(f *pushFixture) {
			f.answer = func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Location", "http://127.0.0.1:1/")
				w.WriteHeader(status)
				io.WriteString(w, text)
			}
		}
	}
	for name, test := range map[string]struct {
		want   string
		change func(f *pushFixture)
	}{
		"off":                 {off, func(f *pushFixture) { f.p.off, f.p.app.key = f.dir+"/words", "" }},
		"off before the push": {off, func(f *pushFixture) { f.onGit(`case "$*" in *ls-remote*) : > ` + f.p.off + `;; esac`) }},
		"no key":              {"refused: key: it cannot be opened", func(f *pushFixture) { f.p.app.key += "x" }},
		"key for the group":   {"refused: key: others than its owner can use it", func(f *pushFixture) { os.Chmod(f.p.app.key, 0o640) }},
		"key for everyone":    {"refused: key: others than its owner can use it", func(f *pushFixture) { os.Chmod(f.p.app.key, 0o604) }},
		"key of another":      {"refused: key: it has the wrong owner", func(f *pushFixture) { f.p.app.owner++ }},
		"more rights":         {token, reply(201, strings.Replace(grant, `"metadata":"read"`, `"workflows":"write"`, 1))},
		"fewer rights":        {token, reply(201, strings.Replace(grant, `"contents":"write",`, "", 1))},
		"other repository":    {token, reply(201, strings.Replace(grant, "owner/demo", "owner/other", 1))},
		"all repositories":    {token, reply(201, strings.Replace(grant, `"repositories"`, `"more"`, 1))},
		"403":                 {"refused: github: it answered 403, not 201", reply(403, grant)},
		"502":                 {"refused: github: it answered 502, not 201", reply(502, grant)},
		"redirect":            {"refused: github: it answered 307, not 201", reply(307, "")},
		"broken JSON":         {"refused: github: its answer cannot be read", reply(201, grant[:50])},
		"no answer": {"refused: github: it did not answer", func(f *pushFixture) {
			f.answer = func(http.ResponseWriter, *http.Request) { panic(http.ErrAbortHandler) }
		}},
		"another push": {"refused: push: another one is running", func(f *pushFixture) {
			key, _ := os.Open(f.p.app.key)
			syscall.Flock(int(key.Fd()), syscall.LOCK_EX)
			f.Cleanup(func() { key.Close() })
		}},
		"limit": {"refused: limits: 0 attempts in 24 hours", func(f *pushFixture) {
			f.p.ledger.perDay = 0
			f.answer = func(http.ResponseWriter, *http.Request) { f.Error("a token was asked for") }
		}},
		"foreign branch": {"refused: branch: on GitHub it is not where the door left it", func(f *pushFixture) { f.run(f.remote, "", "update-ref", ref, f.base) }},
		"branch made meanwhile": {"refused: github: the push failed, or its answer was lost", func(f *pushFixture) {
			f.onGit(`case "$*" in *" push "*) ` + f.git + " --git-dir=" + f.remote + " update-ref " + ref + " " + f.base + ";; esac")
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newPush(t)
			test.change(f)
			expect(t, f.push(), test.want)
			if f.run(f.remote, "", "for-each-ref", "--format=%(objectname)", ref) == f.tip {
				t.Error("it was pushed all the same")
			}
			if rule, _, _ := strings.Cut(strings.TrimPrefix(test.want, "refused: "), ":"); rule == "token" || strings.HasPrefix(test.want, "refused: github: it answered") {
				expectOpen(t, f.p.ledger)
			}
		})
	}
}

// The door dies on either side of the push, or never hears its answer; the next run goes on from what GitHub has.
func TestPushAfterCrash(t *testing.T) {
	for name, code := range map[string]string{"before": "exit 1", "after": `GIT "$@"; exit 1`} {
		t.Run(name, func(t *testing.T) {
			f := newPush(t)
			f.onGit(`case "$*" in *" push "*) ` + strings.Replace(code, "GIT", f.git, 1) + ";; esac")
			expect(t, f.push(), "refused: github: the push failed, or its answer was lost")
			f.onGit("")
			f.offer(f.commit("fix: other text", f.base))
			expect(t, f.push(), "")
			f.expectBranch(f.tip)
			// Deleted by someone else: not made again.
			f.run(f.remote, "", "update-ref", "-d", ref)
			expect(t, f.push(), "refused: branch: on GitHub it is not where the door left it")
		})
	}
}
