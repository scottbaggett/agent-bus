package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

func keyRune(r rune) tea.KeyMsg {
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{r}}
}

func keyType(kt tea.KeyType) tea.KeyMsg {
	return tea.KeyMsg{Type: kt}
}

// collectMsgs executes a tea.Cmd tree and returns all produced messages.
func collectMsgs(cmd tea.Cmd) []tea.Msg {
	if cmd == nil {
		return nil
	}
	msg := cmd()
	if msg == nil {
		return nil
	}
	if batch, ok := msg.(tea.BatchMsg); ok {
		var (
			mu  sync.Mutex
			wg  sync.WaitGroup
			out []tea.Msg
		)
		for _, sub := range batch {
			if sub == nil {
				continue
			}
			wg.Add(1)
			go func(c tea.Cmd) {
				defer wg.Done()
				ms := collectMsgs(c)
				mu.Lock()
				out = append(out, ms...)
				mu.Unlock()
			}(sub)
		}
		wg.Wait()
		return out
	}
	return []tea.Msg{msg}
}

func writeFakeCLI(t *testing.T, script string) string {
	t.Helper()
	dir := t.TempDir()
	p := filepath.Join(dir, "fake-agent-bus")
	if err := os.WriteFile(p, []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AGENT_BUS_CLI", p)
	return p
}

func twoQuestionSnap(includeOld, includeNew bool) *Snapshot {
	s := &Snapshot{
		Now: 300,
		Bus: "/nonexistent-test-bus",
		Seats: []Seat{{
			Addr:   "codex/api.1",
			Tool:   "codex",
			Repo:   "demo",
			Branch: "main",
			Epoch:  295,
		}},
	}
	if includeOld {
		s.Open = append(s.Open, Item{
			ID:      "20261205T100000Z-aaaa1111",
			Epoch:   100,
			From:    "codex/api.1",
			To:      "@lead",
			State:   "question",
			Subject: "OLD question",
		})
	}
	if includeNew {
		s.Open = append(s.Open, Item{
			ID:      "20261205T100100Z-bbbb2222",
			Epoch:   200,
			From:    "codex/api.1",
			To:      "@lead",
			State:   "question",
			Subject: "NEW question",
		})
	}
	return s
}

func highlightedLine(view string) string {
	for _, line := range strings.Split(ansi.Strip(view), "\n") {
		if strings.Contains(line, "› ") {
			return line
		}
	}
	return ""
}

// F05: confirmation pins both the highlighted item and the resolve target to one stable ID.
func TestF05ConfirmPinsDisplayedItemAndActionToSameID(t *testing.T) {
	logFile := filepath.Join(t.TempDir(), "cli.log")
	writeFakeCLI(t, fmt.Sprintf(`printf '%%s\n' "$*" >> %q
if [ "$1" = "show" ]; then
  printf '{"id":"%%s"}\n---\nBody for %%s\n' "$2" "$2"
fi
`, logFile))

	m := newModel()
	m.w, m.h = 160, 40
	mm, _ := m.Update(snapMsg{s: twoQuestionSnap(true, false)})
	m = mm.(model)

	// Open panel on codex/api.1 and enter confirm mode on OLD question.
	mm, _ = m.Update(keyType(tea.KeyEnter))
	m = mm.(model)
	mm, _ = m.Update(keyRune('x'))
	m = mm.(model)
	if m.mode != modeConfirm {
		t.Fatalf("expected modeConfirm, got %v", m.mode)
	}

	// A newer question arrives while the confirmation is open.
	mm, _ = m.Update(snapMsg{s: twoQuestionSnap(true, true)})
	m = mm.(model)

	hl := highlightedLine(m.View())
	if !strings.Contains(hl, "OLD question") {
		t.Fatalf("confirmation highlight drifted from OLD question to: %q", hl)
	}

	// Confirming must resolve the exact item that was highlighted (OLD question).
	mm, cmd := m.Update(keyRune('y'))
	m = mm.(model)
	_ = collectMsgs(cmd)

	raw, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatalf("fake CLI was not invoked: %v", err)
	}
	got := string(raw)
	if !strings.Contains(got, "resolve 20261205T100000Z-aaaa1111 --reason done") {
		t.Fatalf("expected resolve on OLD question, got CLI log:\n%s", got)
	}
}

// F05: reply mode pins both the highlighted item and the reply target to one stable ID.
func TestF05ReplyPinsDisplayedItemAndActionToSameID(t *testing.T) {
	logFile := filepath.Join(t.TempDir(), "cli.log")
	writeFakeCLI(t, fmt.Sprintf(`printf '%%s\n' "$*" >> %q
`, logFile))

	m := newModel()
	m.w, m.h = 160, 40
	mm, _ := m.Update(snapMsg{s: twoQuestionSnap(true, false)})
	m = mm.(model)

	mm, _ = m.Update(keyType(tea.KeyEnter))
	m = mm.(model)
	mm, _ = m.Update(keyRune('r'))
	m = mm.(model)
	if m.mode != modeReply {
		t.Fatalf("expected modeReply, got %v", m.mode)
	}
	m.input.SetValue("ship it")

	// A newer question arrives while composing a reply to OLD question.
	mm, _ = m.Update(snapMsg{s: twoQuestionSnap(true, true)})
	m = mm.(model)

	hl := highlightedLine(m.View())
	if !strings.Contains(hl, "OLD question") {
		t.Fatalf("reply highlight drifted from OLD question to: %q", hl)
	}

	mm, cmd := m.Update(keyType(tea.KeyEnter))
	m = mm.(model)
	_ = collectMsgs(cmd)

	raw, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatalf("fake CLI was not invoked: %v", err)
	}
	if !strings.Contains(string(raw), "reply 20261205T100000Z-aaaa1111 -m ship it") {
		t.Fatalf("expected reply to OLD question, got CLI log:\n%s", string(raw))
	}
}

// F05: if the pinned item disappears during confirm or reply, cancel with a message.
func TestF05VanishedItemCancelsConfirmAndReply(t *testing.T) {
	for _, tc := range []struct {
		name      string
		enterKey  rune
		submitKey tea.KeyMsg
	}{
		{"confirm", 'x', keyRune('y')},
		{"reply", 'r', keyType(tea.KeyEnter)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			logFile := filepath.Join(t.TempDir(), "cli.log")
			writeFakeCLI(t, fmt.Sprintf(`printf '%%s\n' "$*" >> %q
`, logFile))

			m := newModel()
			m.w, m.h = 160, 40
			mm, _ := m.Update(snapMsg{s: twoQuestionSnap(true, false)})
			m = mm.(model)
			mm, _ = m.Update(keyType(tea.KeyEnter))
			m = mm.(model)
			mm, _ = m.Update(keyRune(tc.enterKey))
			m = mm.(model)
			if tc.name == "reply" {
				m.input.SetValue("answer")
			}

			// Refresh where OLD question disappeared and only NEW question remains.
			mm, _ = m.Update(snapMsg{s: twoQuestionSnap(false, true)})
			m = mm.(model)

			if m.mode != modePanel {
				t.Fatalf("expected %s to cancel back to modePanel when item vanished, got mode %v", tc.name, m.mode)
			}
			if m.status == "" {
				t.Fatalf("expected cancellation message when item vanished during %s", tc.name)
			}

			// Pressing the submit key must not resolve or reply to either item.
			_, cmd := m.Update(tc.submitKey)
			_ = collectMsgs(cmd)
			if raw, err := os.ReadFile(logFile); err == nil && len(raw) > 0 {
				t.Fatalf("CLI action should not have run after cancel, got:\n%s", string(raw))
			}
		})
	}
}

// F06: Open In menu never panics at 120x30 with many entries and scrolls to the selection.
func TestF06OpenInMenuClampsAndScrollsAt120x30(t *testing.T) {
	m := newModel()
	m.w, m.h = 120, 30
	dir := t.TempDir()
	snap := &Snapshot{
		Now: 300,
		Seats: []Seat{{
			Addr:   "codex/api.1",
			Tool:   "codex",
			Repo:   "demo",
			Branch: "main",
			Cwd:    dir,
			Pid:    4242,
			Epoch:  299,
		}},
	}
	mm, _ := m.Update(snapMsg{s: snap})
	m = mm.(model)

	// Attach 15 local listening ports to trigger >13 Open In entries.
	for p := 3000; p < 3015; p++ {
		m.services = append(m.services, service{
			PID:  5000 + p,
			Cmd:  "node",
			Port: p,
			Cwd:  dir,
			Up:   []int{4242},
		})
	}

	mm, _ = m.Update(keyRune('o'))
	m = mm.(model)
	if m.mode != modeOpen {
		t.Fatalf("expected modeOpen, got %v", m.mode)
	}
	if len(m.openItems) < 13 {
		t.Fatalf("expected at least 13 open items, got %d", len(m.openItems))
	}

	// Rendering at 120x30 must not panic and must fit exact terminal height.
	out := m.View()
	lines := strings.Split(out, "\n")
	if len(lines) != m.h {
		t.Fatalf("View height = %d, want %d", len(lines), m.h)
	}

	// Scrolling to the last item must keep it visible and highlighted without panic.
	for i := 0; i < len(m.openItems)-1; i++ {
		mm, _ = m.Update(keyType(tea.KeyDown))
		m = mm.(model)
	}
	out = ansi.Strip(m.View())
	hl := highlightedLine(out)
	if !strings.Contains(hl, "3014") {
		t.Fatalf("scrolled Open In menu did not highlight last entry (port 3014); got %q", hl)
	}

	// Small panel heights must never panic in any panel mode.
	for _, sz := range [][2]int{{120, 16}, {80, 10}, {40, 6}, {20, 4}} {
		for _, md := range []mode{modePanel, modeConfirm, modeReply, modeOpen} {
			m.mode = md
			_ = m.panelView(sz[0], sz[1])
		}
	}
}

// F13a: pressing 'o' from overview preserves the panel body-fetch command.
func TestF13OverviewOpenFetchesPanelBody(t *testing.T) {
	writeFakeCLI(t, `if [ "$1" = "show" ]; then
  printf '{"id":"%s"}\n---\n# Subject\nFull question body text\n' "$2"
fi
`)

	m := newModel()
	m.w, m.h = 160, 40
	snap := twoQuestionSnap(true, false)
	snap.Seats[0].Cwd = t.TempDir()
	mm, _ := m.Update(snapMsg{s: snap})
	m = mm.(model)

	// Press 'o' directly from overview (modeNormal).
	mm, cmd := m.Update(keyRune('o'))
	m = mm.(model)
	if m.mode != modeOpen {
		t.Fatalf("expected modeOpen, got %v", m.mode)
	}

	// Execute returned commands and feed resulting messages back into Update.
	for _, msg := range collectMsgs(cmd) {
		mm, _ = m.Update(msg)
		m = mm.(model)
	}

	// Close Open In menu to inspect the panel body.
	mm, _ = m.Update(keyType(tea.KeyEsc))
	m = mm.(model)

	view := ansi.Strip(m.View())
	if !strings.Contains(view, "Full question body text") {
		t.Fatalf("panel body stuck loading after overview 'o'; view:\n%s", view)
	}
}

// F13b: a transient show error does not leave the body stuck on "loading …" and retries.
func TestF13TransientShowErrorDoesNotStickLoadingAndRetries(t *testing.T) {
	flagFile := filepath.Join(t.TempDir(), "should-succeed")
	writeFakeCLI(t, fmt.Sprintf(`if [ "$1" = "show" ]; then
  if [ -f %q ]; then
    printf '{"id":"%%s"}\n---\nRecovered body content\n' "$2"
    exit 0
  fi
  echo "transient read error" >&2
  exit 1
fi
`, flagFile))

	m := newModel()
	m.w, m.h = 160, 40
	snap := twoQuestionSnap(true, false)
	mm, _ := m.Update(snapMsg{s: snap})
	m = mm.(model)

	// Open panel; first show fails transiently.
	mm, cmd := m.Update(keyType(tea.KeyEnter))
	m = mm.(model)
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(showMsg); ok {
			mm, _ = m.Update(sm)
			m = mm.(model)
		}
	}

	view := ansi.Strip(m.View())
	if strings.Contains(view, "loading …") {
		t.Fatalf("body stayed on 'loading …' after show error:\n%s", view)
	}

	// Now show succeeds; next refresh (snapMsg) must retry and render the body.
	if err := os.WriteFile(flagFile, []byte("ok"), 0o644); err != nil {
		t.Fatal(err)
	}
	mm, cmd = m.Update(snapMsg{s: snap})
	m = mm.(model)
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(showMsg); ok {
			mm, _ = m.Update(sm)
			m = mm.(model)
		}
	}

	view = ansi.Strip(m.View())
	if !strings.Contains(view, "Recovered body content") {
		t.Fatalf("body was not retried after transient show error; view:\n%s", view)
	}
}

// F14: unchanged transcript refresh preserves chat detail scroll offset.
func TestF14UnchangedTranscriptRefreshPreservesChatScroll(t *testing.T) {
	var bodyLines []string
	for i := 1; i <= 60; i++ {
		bodyLines = append(bodyLines, fmt.Sprintf("detail line %02d", i))
	}
	longText := strings.Join(bodyLines, "\n")

	m := newModel()
	m.w, m.h = 120, 30
	seat := Seat{Addr: "claude/web.1", Tool: "claude", Epoch: 299}
	m.snap = &Snapshot{Now: 300, Bus: "/nonexistent-test-bus", Seats: []Seat{seat}}
	ev1 := tEvent{Epoch: 200, Kind: "asked", Text: "earlier prompt"}
	ev2 := tEvent{Epoch: 250, Kind: "said", Text: longText}
	ctx := ctxMsg{
		seat.Addr: {OK: true, Events: []tEvent{ev1, ev2}},
	}

	_ = m.openChat(seat, "")
	mm, _ := m.Update(ctx)
	m = mm.(model)

	// Scroll down in the detail pane.
	mm, _ = m.Update(tea.KeyMsg{Type: tea.KeyCtrlD})
	m = mm.(model)
	wantOffset := m.chatView.YOffset
	if wantOffset <= 0 {
		t.Fatalf("expected non-zero scroll offset after ctrl+d, got %d", wantOffset)
	}

	// An unchanged transcript refresh arrives (as happens every 5s on tick).
	mm, _ = m.Update(ctx)
	m = mm.(model)

	if m.chatView.YOffset != wantOffset {
		t.Fatalf("unchanged transcript refresh reset chatView.YOffset from %d to %d", wantOffset, m.chatView.YOffset)
	}

	// Moving to a different timeline entry still resets scroll to the top.
	mm, _ = m.Update(keyType(tea.KeyUp))
	m = mm.(model)
	if m.chatView.YOffset != 0 {
		t.Fatalf("switching chat entry kept YOffset=%d, want 0", m.chatView.YOffset)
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

	errView := ansi.Strip(m.View())
	if !strings.Contains(strings.ToLower(errView), "ctrl+r") {
		t.Errorf("startup error screen omits ctrl+r guidance:\n%s", errView)
	}

	// Simulate retry window elapsing and a tick arriving without triggering host lsof scans.
	m.servicesAt = time.Now()
	m.lastLoad = time.Now().Add(-10 * time.Second)
	mm, cmd := m.Update(tickMsg(time.Now()))
	m = mm.(model)
	if !m.loading {
		t.Fatal("expected tick after startup snapshot error to start a retry (m.loading == true)")
	}

	var gotSnap *Snapshot
	for _, msg := range collectMsgs(cmd) {
		if sm, ok := msg.(snapMsg); ok && sm.err == nil && sm.s != nil {
			gotSnap = sm.s
		}
	}
	if gotSnap == nil {
		t.Fatal("tick after startup snapshot error did not execute loadSnapshot retry")
	}
}

// F17: opening a PR reports failure when the 'open' launcher is missing, and success when it works.
func TestF17OpenPRReportsFailureWhenLauncherMissing(t *testing.T) {
	emptyBin := t.TempDir()
	t.Setenv("PATH", emptyBin)

	m := newModel()
	m.w, m.h = 160, 40
	seat := Seat{Addr: "codex/api.1", Tool: "codex", Repo: "demo", Branch: "fix/x", Cwd: t.TempDir(), Epoch: 299}
	m.snap = &Snapshot{Now: 300, Seats: []Seat{seat}}
	m.git[seat.Addr] = gitInfo{
		Branch: "fix/x",
		At:     time.Now(),
		PR:     &prInfo{Kind: "PR", Number: 99, URL: "https://example.com/pr/99"},
	}

	mm, _ := m.Update(keyRune('p'))
	m = mm.(model)

	if strings.HasPrefix(m.status, "✓") {
		t.Fatalf("expected failure status when 'open' is missing, got: %q", m.status)
	}
	if !strings.HasPrefix(m.status, "✗") {
		t.Fatalf("expected error status prefixed with ✗, got: %q", m.status)
	}

	// Positive control: fake 'open' succeeds.
	fakeOpen := filepath.Join(emptyBin, "open")
	if err := os.WriteFile(fakeOpen, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	mm, _ = m.Update(keyRune('p'))
	m = mm.(model)
	if m.status != "✓ opened PR #99" {
		t.Fatalf("expected success status with working open launcher, got: %q", m.status)
	}
}
