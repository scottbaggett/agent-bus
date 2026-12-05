package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

func questionSnap(items ...Item) *Snapshot {
	return &Snapshot{
		Now:   300,
		Bus:   "/nonexistent-test-bus",
		Seats: []Seat{{Addr: "codex/api.1", Tool: "codex", Repo: "demo", Branch: "main", Epoch: 295}},
		Open:  items,
	}
}

func highlightedLine(view string) string {
	for _, line := range strings.Split(ansi.Strip(view), "\n") {
		if strings.Contains(line, "› ") {
			return line
		}
	}
	return ""
}

// F05: confirm and reply pin both the highlighted item and the action to one stable ID.
func TestF05ModalPinsDisplayedItemAndActionToSameID(t *testing.T) {
	oldQ := Item{ID: "20261205T100000Z-aaaa1111", Epoch: 100, From: "codex/api.1", To: "@lead", State: "question", Subject: "OLD question"}
	newQ := Item{ID: "20261205T100100Z-bbbb2222", Epoch: 200, From: "codex/api.1", To: "@lead", State: "question", Subject: "NEW question"}

	for _, tc := range []struct {
		name, replyText, wantCmd string
		enterKey                 rune
		submitKey                tea.KeyMsg
	}{
		{"confirm", "", "resolve 20261205T100000Z-aaaa1111 --reason done", 'x', keyRune('y')},
		{"reply", "ship it", "reply 20261205T100000Z-aaaa1111 -m ship it", 'r', keyType(tea.KeyEnter)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			logFile := filepath.Join(t.TempDir(), "cli.log")
			writeFakeCLI(t, fmt.Sprintf("printf '%%s\\n' \"$*\" >> %q\n", logFile))

			m := newModel()
			m.w, m.h = 160, 40
			mm, _ := m.Update(snapMsg{s: questionSnap(oldQ)})
			mm, _ = mm.(model).Update(keyType(tea.KeyEnter))
			mm, _ = mm.(model).Update(keyRune(tc.enterKey))
			m = mm.(model)
			if tc.replyText != "" {
				m.input.SetValue(tc.replyText)
			}

			mm, _ = m.Update(snapMsg{s: questionSnap(oldQ, newQ)})
			m = mm.(model)
			if hl := highlightedLine(m.View()); !strings.Contains(hl, "OLD question") {
				t.Fatalf("%s highlight drifted from OLD question to: %q", tc.name, hl)
			}

			_, cmd := m.Update(tc.submitKey)
			_ = collectMsgs(cmd)
			raw, err := os.ReadFile(logFile)
			if err != nil || !strings.Contains(string(raw), tc.wantCmd) {
				t.Fatalf("want %q in CLI log, got err=%v log=%q", tc.wantCmd, err, string(raw))
			}
		})
	}
}

// F05: vanished item keeps modal active so typing never triggers hotkeys, and refuses on submit.
func TestF05VanishedItemCancelsConfirmAndReply(t *testing.T) {
	oldQ := Item{ID: "20261205T100000Z-aaaa1111", Epoch: 100, From: "codex/api.1", To: "@lead", State: "question", Subject: "OLD question"}
	newQ := Item{ID: "20261205T100100Z-bbbb2222", Epoch: 200, From: "codex/api.1", To: "@lead", State: "question", Subject: "NEW question"}

	for _, tc := range []struct {
		name, typeAfter string
		enterKey        rune
		submitKey       tea.KeyMsg
	}{
		{"confirm", "", 'x', keyRune('y')},
		{"reply", "except", 'r', keyType(tea.KeyEnter)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			logFile := filepath.Join(t.TempDir(), "cli.log")
			writeFakeCLI(t, fmt.Sprintf("printf '%%s\\n' \"$*\" >> %q\n", logFile))

			m := newModel()
			m.w, m.h = 160, 40
			mm, _ := m.Update(snapMsg{s: questionSnap(oldQ)})
			mm, _ = mm.(model).Update(keyType(tea.KeyEnter))
			mm, _ = mm.(model).Update(keyRune(tc.enterKey))
			mm, _ = mm.(model).Update(snapMsg{s: questionSnap(newQ)})
			m = mm.(model)

			for _, r := range tc.typeAfter {
				mm, cmd := m.Update(keyRune(r))
				m = mm.(model)
				if m.mode != modeReply {
					_ = collectMsgs(cmd)
				}
			}
			mm, cmd := m.Update(tc.submitKey)
			m = mm.(model)
			_ = collectMsgs(cmd)

			if m.mode != modePanel || !strings.Contains(m.status, "canceled") {
				t.Fatalf("expected cancel back to modePanel with message, got mode=%v status=%q", m.mode, m.status)
			}
			if raw, err := os.ReadFile(logFile); err == nil && len(raw) > 0 {
				t.Fatalf("no CLI action should run after vanished item, got:\n%s", string(raw))
			}
		})
	}
}

// F05: stacked long reply shows its end and bottom border; vanished panel item keeps cursor position.
func TestF05StackedLongReplyAndCursorRetention(t *testing.T) {
	q1 := Item{ID: "20261205T100300Z-1111", Epoch: 300, From: "codex/api.1", To: "@lead", State: "question", Subject: "Q1"}
	q2 := Item{ID: "20261205T100200Z-2222", Epoch: 200, From: "codex/api.1", To: "@lead", State: "question", Subject: "Q2"}
	q3 := Item{ID: "20261205T100100Z-3333", Epoch: 100, From: "codex/api.1", To: "@lead", State: "question", Subject: "Q3"}

	m := newModel()
	m.w, m.h = 120, 30
	mm, _ := m.Update(snapMsg{s: questionSnap(q1, q2, q3)})
	mm, _ = mm.(model).Update(keyType(tea.KeyEnter))
	mm, _ = mm.(model).Update(keyType(tea.KeyDown)) // select Q2 (index 1)
	mm, _ = mm.(model).Update(snapMsg{s: questionSnap(q1, q3)})
	m = mm.(model)
	if n, ok := m.selectedNeed(); !ok || n.ID != q3.ID {
		t.Fatalf("expected selection to stay at index 1 (Q3), got %+v (ok=%v)", n, ok)
	}

	mm, _ = m.Update(keyRune('r'))
	m = mm.(model)
	tail := "TAIL-END-300"
	m.input.SetValue(strings.Repeat("a", 300-len(tail)) + tail)
	m.input.CursorEnd()
	out := ansi.Strip(m.View())
	if !strings.Contains(out, tail) || !strings.Contains(out, "╰") || !strings.Contains(out, "╯") {
		t.Fatalf("stacked 300-char reply clipped tail or bottom border:\n%s", out)
	}
}

// F06: Open In menu never panics at 120x30 with 13+ entries and scrolls to the last entry.
func TestF06OpenInMenuClampsAndScrollsAt120x30(t *testing.T) {
	m := newModel()
	m.w, m.h = 120, 30
	dir := t.TempDir()
	snap := questionSnap()
	snap.Seats[0].Cwd, snap.Seats[0].Pid = dir, 4242
	mm, _ := m.Update(snapMsg{s: snap})
	m = mm.(model)

	for p := 3000; p < 3015; p++ {
		m.services = append(m.services, service{PID: 5000 + p, Cmd: "node", Port: p, Cwd: dir, Up: []int{4242}})
	}
	mm, _ = m.Update(keyRune('o'))
	m = mm.(model)
	if m.mode != modeOpen || len(m.openItems) < 13 {
		t.Fatalf("expected modeOpen with >=13 items, got mode=%v len=%d", m.mode, len(m.openItems))
	}
	if lines := strings.Split(m.View(), "\n"); len(lines) != m.h {
		t.Fatalf("View height = %d, want %d", len(lines), m.h)
	}
	for i := 0; i < len(m.openItems)-1; i++ {
		mm, _ = m.Update(keyType(tea.KeyDown))
		m = mm.(model)
	}
	if hl := highlightedLine(m.View()); !strings.Contains(hl, "3014") {
		t.Fatalf("scrolled Open In menu did not highlight port 3014; got %q", hl)
	}
}

// F13a: overview 'o' preserves the panel body-fetch command.
func TestF13OverviewOpenFetchesPanelBody(t *testing.T) {
	writeFakeCLI(t, "if [ \"$1\" = \"show\" ]; then printf '{\"id\":\"%s\"}\\n---\\n# Subj\\nFull body text\\n' \"$2\"; fi\n")
	q := Item{ID: "20261205T100000Z-aaaa1111", Epoch: 100, From: "codex/api.1", To: "@lead", State: "question", Subject: "OLD"}
	snap := questionSnap(q)
	snap.Seats[0].Cwd = t.TempDir()

	m := newModel()
	m.w, m.h = 160, 40
	mm, _ := m.Update(snapMsg{s: snap})
	mm, cmd := mm.(model).Update(keyRune('o'))
	m = mm.(model)
	for _, msg := range collectMsgs(cmd) {
		mm, _ = m.Update(msg)
		m = mm.(model)
	}
	mm, _ = m.Update(keyType(tea.KeyEsc))
	if view := ansi.Strip(mm.(model).View()); !strings.Contains(view, "Full body text") {
		t.Fatalf("body stayed loading after overview 'o':\n%s", view)
	}
}

// F13b: transient show error displays an error (not 'loading …') and retries on refresh.
func TestF13TransientShowErrorDoesNotStickLoadingAndRetries(t *testing.T) {
	flag := filepath.Join(t.TempDir(), "ok")
	writeFakeCLI(t, fmt.Sprintf(`if [ "$1" = "show" ]; then
  if [ -f %q ]; then printf '{"id":"%%s"}\n---\nRecovered body\n' "$2"; exit 0; fi
  echo "transient error" >&2; exit 1
fi
`, flag))
	q := Item{ID: "20261205T100000Z-aaaa1111", Epoch: 100, From: "codex/api.1", To: "@lead", State: "question", Subject: "OLD"}
	snap := questionSnap(q)

	m := newModel()
	m.w, m.h = 160, 40
	mm, _ := m.Update(snapMsg{s: snap})
	mm, cmd := mm.(model).Update(keyType(tea.KeyEnter))
	m = mm.(model)
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(showMsg); ok {
			mm, _ = m.Update(sm)
			m = mm.(model)
		}
	}
	if view := ansi.Strip(m.View()); strings.Contains(view, "loading …") {
		t.Fatalf("body stayed on 'loading …' after show error:\n%s", view)
	}

	_ = os.WriteFile(flag, []byte("1"), 0o644)
	mm, cmd = m.Update(snapMsg{s: snap})
	m = mm.(model)
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(showMsg); ok {
			mm, _ = m.Update(sm)
			m = mm.(model)
		}
	}
	if view := ansi.Strip(m.View()); !strings.Contains(view, "Recovered body") {
		t.Fatalf("body was not retried after transient show error:\n%s", view)
	}
}

// F14: unchanged transcript refresh preserves chat detail scroll; switching entries resets it.
func TestF14UnchangedTranscriptRefreshPreservesChatScroll(t *testing.T) {
	var lines []string
	for i := 1; i <= 60; i++ {
		lines = append(lines, fmt.Sprintf("detail line %02d", i))
	}
	m := newModel()
	m.w, m.h = 120, 30
	seat := Seat{Addr: "claude/web.1", Tool: "claude", Epoch: 299}
	m.snap = &Snapshot{Now: 300, Bus: "/nonexistent-test-bus", Seats: []Seat{seat}}
	ctx := ctxMsg{seat.Addr: {OK: true, Events: []tEvent{
		{Epoch: 200, Kind: "asked", Text: "earlier prompt"},
		{Epoch: 250, Kind: "said", Text: strings.Join(lines, "\n")},
	}}}

	_ = m.openChat(seat, "")
	mm, _ := m.Update(ctx)
	mm, _ = mm.(model).Update(tea.KeyMsg{Type: tea.KeyCtrlD})
	m = mm.(model)
	want := m.chatView.YOffset
	if want <= 0 {
		t.Fatalf("expected non-zero YOffset after ctrl+d, got %d", want)
	}
	mm, _ = m.Update(ctx)
	if got := mm.(model).chatView.YOffset; got != want {
		t.Fatalf("unchanged refresh reset YOffset from %d to %d", want, got)
	}
	mm, _ = mm.(model).Update(keyType(tea.KeyUp))
	if got := mm.(model).chatView.YOffset; got != 0 {
		t.Fatalf("switching entry kept YOffset=%d, want 0", got)
	}
}

// F16: startup snapshot failure shows ctrl+r guidance and retries on tick.
func TestF16StartupSnapshotFailureRetriesOnTickAndShowsCtrlR(t *testing.T) {
	writeFakeCLI(t, `if [ "$1" = "snapshot" ]; then
  printf '{"now":300,"bus":"/nonexistent-test-bus","seats":[],"open":[],"attention":[],"recent":[],"peers":[],"roles":{},"lanes":[]}\n'
fi
`)
	m := newModel()
	m.w, m.h = 100, 30
	mm, _ := m.Update(snapMsg{err: errors.New("temporary startup error")})
	m = mm.(model)

	if v := ansi.Strip(m.View()); !strings.Contains(strings.ToLower(v), "ctrl+r") {
		t.Errorf("startup error screen omits ctrl+r guidance:\n%s", v)
	}
	m.servicesAt = time.Now()
	m.lastLoad = time.Now().Add(-10 * time.Second)
	mm, cmd := m.Update(tickMsg(time.Now()))
	m = mm.(model)
	if !m.loading {
		t.Fatal("expected tick after startup failure to schedule retry")
	}
	var gotSnap *Snapshot
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(snapMsg); ok && sm.err == nil {
			gotSnap = sm.s
		}
	}
	if gotSnap == nil {
		t.Fatal("tick after startup failure did not execute loadSnapshot")
	}
}

// F17: opening a PR reports failure when 'open' is missing and success when it works.
func TestF17OpenPRReportsFailureWhenLauncherMissing(t *testing.T) {
	bin := t.TempDir()
	t.Setenv("PATH", bin)

	m := newModel()
	m.w, m.h = 160, 40
	snap := questionSnap()
	snap.Seats[0].Cwd = t.TempDir()
	m.snap = snap
	m.git[snap.Seats[0].Addr] = gitInfo{
		Branch: "fix/x",
		At:     time.Now(),
		PR:     &prInfo{Kind: "PR", Number: 99, URL: "https://example.com/pr/99"},
	}

	mm, _ := m.Update(keyRune('p'))
	if st := mm.(model).status; !strings.HasPrefix(st, "✗") {
		t.Fatalf("expected error status when 'open' is missing, got %q", st)
	}
	if err := os.WriteFile(filepath.Join(bin, "open"), []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	mm, _ = m.Update(keyRune('p'))
	if st := mm.(model).status; st != "✓ opened PR #99" {
		t.Fatalf("expected success with working 'open', got %q", st)
	}
}
