package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	user = "opencode"
	// The prefix keeps sibling sites from setting it.
	sessionCookie = "__Host-agent_way_in"
	sessionFor    = 30 * 24 * time.Hour
	minPassword   = 16
)

// keys are the password of the way in, which the agent must never see, and that of its server, which it can read.
type keys struct{ outside, server string }

// readKeys refuses a password of the way in that agentGroup could read.
func readKeys(outside, server string, owner, agentGroup uint32) (k keys, err error) {
	if k.outside, err = readPassword(outside, owner); err != nil {
		return keys{}, err
	}
	if agentGroup == 0 {
		return keys{}, errors.New("the agent's group is not given")
	}
	info, err := os.Stat(outside)
	if err != nil {
		return keys{}, err
	}
	if stat, ok := info.Sys().(*syscall.Stat_t); !ok || stat.Gid == agentGroup {
		return keys{}, fmt.Errorf("%s belongs to the agent's group %d", outside, agentGroup)
	}
	if k.server, err = readPassword(server, owner); err != nil {
		return keys{}, err
	}
	if k.outside == k.server {
		return keys{}, fmt.Errorf("%s and %s must differ: the agent can read the second", outside, server)
	}
	return k, nil
}

func readPassword(file string, owner uint32) (string, error) {
	if err := ownedBy(file, owner, 0o027); err != nil {
		return "", err
	}
	content, err := os.ReadFile(file)
	if err != nil {
		return "", err
	}
	password := strings.TrimSuffix(string(content), "\n")
	if len(password) < minPassword || strings.ContainsAny(password, "\r\n") {
		return "", fmt.Errorf("%s must hold one line of at least %d characters", file, minPassword)
	}
	return password, nil
}

func (k keys) sign(expires string) []byte {
	mac := hmac.New(sha256.New, []byte(k.outside))
	mac.Write([]byte(sessionCookie + " " + expires))
	return mac.Sum(nil)
}

func (k keys) session(expires time.Time) string {
	seconds := strconv.FormatInt(expires.Unix(), 10)
	return seconds + "." + base64.RawURLEncoding.EncodeToString(k.sign(seconds))
}

func (k keys) hasSession(r *http.Request) bool {
	cookie, err := r.Cookie(sessionCookie)
	if err != nil {
		return false
	}
	seconds, mac, _ := strings.Cut(cookie.Value, ".")
	got, err := base64.RawURLEncoding.DecodeString(mac)
	expires, notNumber := strconv.ParseInt(seconds, 10, 64)
	return errors.Join(err, notNumber) == nil && hmac.Equal(got, k.sign(seconds)) && time.Now().Unix() < expires
}

// refusals logs why logins fail, each reason at most once a minute: whoever reaches the port decides how many there are.
type refusals struct {
	log                    *log.Logger
	now                    func() time.Time
	name, password, server limit
}

func newRefusals(logger *log.Logger, now func() time.Time) *refusals {
	return &refusals{log: logger, now: now, name: limit{most: 1}, password: limit{most: 1}, server: limit{most: 1}}
}

func (f *refusals) add(reason *limit, text string) {
	ok, missed := reason.take(f.now())
	if !ok {
		return
	}
	if missed > 0 {
		text += fmt.Sprintf(", %d more since the last such line", missed)
	}
	f.log.Print("login refused: ", text)
}

func same(a, b string) bool { return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1 }

// admit answers a request without the password or a session itself.
func (k keys) admit(w http.ResponseWriter, r *http.Request, failed *refusals) bool {
	if k.hasSession(r) {
		return true
	}
	name, password, given := r.BasicAuth()
	rightName, rightPassword, serverPassword := same(name, user), same(password, k.outside), same(password, k.server)
	if rightName && rightPassword {
		// Browsers do not repeat the password on every WebSocket.
		http.SetCookie(w, &http.Cookie{Name: sessionCookie, Value: k.session(time.Now().Add(sessionFor)), Path: "/",
			MaxAge: int(sessionFor.Seconds()), Secure: true, HttpOnly: true, SameSite: http.SameSiteLaxMode})
		return true
	}
	switch {
	case !given:
	case !rightName:
		failed.add(&failed.name, "wrong user name")
	case serverPassword:
		failed.add(&failed.server, "the password is the server's own, not the way in's")
	default:
		failed.add(&failed.password, "wrong password")
	}
	// Only a page or a program asks for the password, not a request of the web app.
	if mode := r.Header.Get("Sec-Fetch-Mode"); mode == "" || mode == "navigate" {
		w.Header().Set("WWW-Authenticate", `Basic realm="OpenCode"`)
	}
	http.Error(w, "agent-proxy: password needed", http.StatusUnauthorized)
	return false
}
