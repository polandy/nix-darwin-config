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
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strings"
	"syscall"
	"time"
)

// app is the GitHub App whose key the door holds.
type app struct {
	api, id, installation, key string
	owner                      int // The key's: the account that the door runs as.
}

// github speaks to one repository.
type github struct{ api, repo, token string }

// Its errors are dropped, and a redirect is an answer like any other: nothing may carry the token elsewhere.
var client = &http.Client{
	Transport:     &http.Transport{},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

// jwt proves to GitHub that the door has the key; it is good for less than the 10 minutes that GitHub allows.
func (a app) jwt(now time.Time) (string, error) {
	file, err := os.Open(a.key)
	if err != nil {
		return "", refuse("key", "it cannot be opened")
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Mode().Perm()&0o077 != 0 {
		return "", refuse("key", "others than its owner can use it")
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || int(stat.Uid) != a.owner {
		return "", refuse("key", "it has the wrong owner")
	}
	data, _ := io.ReadAll(file)
	block, _ := pem.Decode(data)
	if block == nil {
		return "", refuse("key", "it cannot be read")
	}
	key, err := x509.ParsePKCS1PrivateKey(block.Bytes)
	if err != nil {
		return "", refuse("key", "it cannot be read")
	}
	encode := base64.RawURLEncoding.EncodeToString
	text := encode([]byte(`{"alg":"RS256","typ":"JWT"}`)) + "." +
		encode(fmt.Appendf(nil, `{"iat":%d,"exp":%d,"iss":%q}`, now.Unix()-60, now.Unix()+8*60, a.id))
	hash := sha256.Sum256([]byte(text))
	signature, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, hash[:])
	if err != nil {
		return "", refuse("key", "it cannot sign")
	}
	return text + "." + encode(signature), nil
}

// connect gets a token for this one repository and the two rights, and takes none that can do more.
func (a app) connect(ctx context.Context, repo string, now time.Time) (github, error) {
	jwt, err := a.jwt(now)
	if err != nil {
		return github{}, err
	}
	_, name, _ := strings.Cut(repo, "/")
	rights := map[string]string{"contents": "write", "pull_requests": "write"}
	var answer struct {
		Token        string
		Permissions  map[string]string
		Repositories []struct {
			Name string `json:"full_name"`
		}
	}
	gh := github{a.api, repo, jwt}
	if err := gh.call(ctx, "POST", "/app/installations/"+a.installation+"/access_tokens", http.StatusCreated,
		map[string]any{"repositories": []string{name}, "permissions": rights}, &answer); err != nil {
		return github{}, err
	}
	if answer.Permissions["metadata"] == "read" {
		delete(answer.Permissions, "metadata") // Every App has it.
	}
	if !maps.Equal(answer.Permissions, rights) || len(answer.Repositories) != 1 || !strings.EqualFold(answer.Repositories[0].Name, repo) || answer.Token == "" {
		return github{}, refuse("token", "GitHub gave one with other rights, or for another repository")
	}
	gh.token = answer.Token
	return gh, nil
}

type pull struct {
	Number int
	State  string
	Head   struct {
		Ref  string
		Repo struct {
			Name string `json:"full_name"`
		}
	}
	Base struct{ Ref string }
}

var errClosed = refuse("pr", "that of this task is closed or merged")

func (p pull) open() bool   { return p.State == "open" }
func (p pull) closed() bool { return p.State == "closed" } // Merged ones too.

func (g github) isOf(p pull, task string) bool {
	return p.Number > 0 && (p.open() || p.closed()) && p.Head.Ref == "agent/"+task && strings.EqualFold(p.Head.Repo.Name, g.repo)
}

const maxPulls = 100 // On one page; GitHub gives no more.

// pulls returns every PR of the task's branch, closed ones too.
func (g github) pulls(ctx context.Context, task string) (list []pull, err error) {
	owner, _, _ := strings.Cut(g.repo, "/")
	if err := g.call(ctx, "GET", "/repos/"+g.repo+fmt.Sprintf("/pulls?state=all&per_page=%d&head=", maxPulls)+url.QueryEscape(owner+":agent/"+task), http.StatusOK, nil, &list); err != nil {
		return nil, err
	}
	// Were the filter ignored, the task's own PR could be missing.
	if list == nil || slices.ContainsFunc(list, func(p pull) bool { return !g.isOf(p, task) }) {
		return nil, refuse("github", "it did not answer with the PRs of this task")
	}
	if len(list) >= maxPulls {
		return nil, refuse("github", "this task may have more PRs than it lists at once")
	}
	return list, nil
}

// writePull updates the task's PR, or creates it when the number is 0, and returns its number.
func (g github) writePull(ctx context.Context, number int, task string, text map[string]string) (int, error) {
	method, path, status := "POST", "", http.StatusCreated
	if number != 0 {
		method, path, status = "PATCH", fmt.Sprintf("/%d", number), http.StatusOK
	}
	var answer pull
	if err := g.call(ctx, method, "/repos/"+g.repo+"/pulls"+path, status, text, &answer); err != nil {
		return 0, err
	}
	if !g.isOf(answer, task) || answer.Base.Ref != "main" || number != 0 && answer.Number != number {
		return 0, refuse("github", "it did not answer with the PR of this task")
	}
	if answer.closed() { // Since it was asked.
		return 0, errClosed
	}
	return answer.Number, nil
}

func (g github) call(ctx context.Context, method, path string, status int, in, out any) error {
	var body io.Reader
	if in != nil {
		data, _ := json.Marshal(in) // Cannot fail: strings, in maps and lists.
		body = bytes.NewReader(data)
	}
	request, err := http.NewRequestWithContext(ctx, method, g.api+path, body)
	if err != nil {
		return refuse("github", "the request cannot be made")
	}
	request.Header.Set("Accept", "application/vnd.github+json")
	request.Header.Set("Authorization", "Bearer "+g.token)
	request.Header.Set("User-Agent", "agent-door")
	request.Header.Set("X-GitHub-Api-Version", "2026-03-10")
	response, err := client.Do(request)
	fail := func(format string, args ...any) error {
		if ctx.Err() != nil {
			return refuse("time", tooLong)
		}
		return refuse("github", format, args...)
	}
	if err != nil {
		return fail("it did not answer")
	}
	defer response.Body.Close()
	if response.StatusCode != status {
		return fail("it answered %d, not %d", response.StatusCode, status)
	}
	if json.NewDecoder(io.LimitReader(response.Body, 4<<20)).Decode(out) != nil {
		return fail("its answer cannot be read")
	}
	return nil
}
