// agent-bus-tui: a live view of the bus. Run it as `agent-bus tui`.
//
// It reads `agent-bus snapshot`, refreshes when the ledger changes, and runs
// the CLI (as you, @lead) for every action. It never writes the bus itself.
package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/charmbracelet/bubbles/textinput"
	"github.com/charmbracelet/bubbles/viewport"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/charmbracelet/x/ansi"
)

var version = "dev"

const (
	paneAgents = iota
	paneWork   // unused; kept so cursor indexes stay stable
)

type mode int

const (
	modeNormal mode = iota
	modePanel
	modeReply
	modeConfirm
	modeHelp
	modeChat
	modeOpen
	modeSearch
)

type bodyEntry struct {
	text, err string
	done      bool
}

type model struct {
	w, h     int
	snap     *Snapshot
	err      error
	loading  bool
	stamp    string
	lastLoad time.Time
	cursor   [2]int
	mode     mode
	status   string
	statusAt time.Time
	input    textinput.Model
	seen     map[string]time.Time

	// The side panel: what the selected agent needs from you.
	panel       tile
	panelNeedID string
	bodies      map[string]bodyEntry

	chatSeat     Seat
	chatPeer     string
	chatMsgs     []chatMsg
	chatBus      []chatMsg // its bus history; chatMsgs adds its transcript
	chatStamp    string
	chatView     viewport.Model
	chatSending  bool
	chatNote     string
	chatSel      int
	chatFollow   bool // keep the newest entry selected as new ones arrive
	chatRendered string

	titles     map[string]string // session titles, when an agent set no focus
	titlesAt   time.Time
	services   []service
	servicesAt time.Time
	scanning   bool
	openItems  []openItem
	openSel    int
	query      string              // "/" search over the grid
	ctx        map[string]agentCtx // from session transcripts
	ctxAt      time.Time
	ctxLoading bool
	git        map[string]gitInfo
	view       int  // viewTeams, viewGraph or viewBots
	showIdle   bool // unfold agents idle over staleAfter
}

const (
	viewTeams = iota
	viewGraph
	viewBots
	viewCount
)

type snapMsg struct {
	s   *Snapshot
	err error
}
type tickMsg time.Time
type actionMsg struct {
	what string
	out  string
	err  error
}
type showMsg struct {
	id, out string
	err     error
}

func loadCmd() tea.Cmd {
	return func() tea.Msg { s, err := loadSnapshot(); return snapMsg{s, err} }
}

func tick() tea.Cmd {
	return tea.Tick(time.Second, func(t time.Time) tea.Msg { return tickMsg(t) })
}

func actionCmd(what string, args ...string) tea.Cmd {
	return func() tea.Msg { out, err := run(args...); return actionMsg{what, out, err} }
}

func showCmd(id string) tea.Cmd {
	return func() tea.Msg { out, err := run("show", id); return showMsg{id, out, err} }
}

func newModel() model {
	ti := textinput.New()
	ti.CharLimit = 4000
	ti.Prompt = ""
	return model{loading: true, input: ti, seen: map[string]time.Time{}, bodies: map[string]bodyEntry{}, titles: map[string]string{},
		ctx: map[string]agentCtx{}, git: map[string]gitInfo{}}
}

func (m model) Init() tea.Cmd { return tea.Batch(loadCmd(), tick(), scanServicesCmd()) }

func (m model) needsCount() int {
	n := 0
	for _, v := range m.needs() {
		n += len(v)
	}
	return n
}

// ---- layout

const panelMin = 44

func (m model) panelOpen() bool {
	return m.mode == modePanel || m.mode == modeReply || m.mode == modeConfirm || m.mode == modeOpen
}

// stackAt is the width below which the panel goes under the agents instead
// of beside them: beside, both would be too narrow to read.
const stackAt = 140

func (m model) stacked() bool { return m.panelOpen() && m.w < stackAt }

// panelH is the panel's height when it sits under the agents.
func (m model) panelH() int {
	if !m.stacked() {
		return 0
	}
	return max(14, m.h*55/100)
}

// panelW is the side panel's width when it is open beside the agents, 0
// otherwise.
func (m model) panelW() int {
	if !m.panelOpen() || m.stacked() {
		return 0
	}
	w := m.w * 2 / 5
	if w < panelMin {
		w = panelMin
	}
	if w > m.w-tileW-6 {
		w = m.w - tileW - 6
	}
	return w
}

// feedH is the LIVE pane's height: at least 6 rows, and whatever the agents
// pane doesn't need, up to half the screen.
func (m model) feedH() int {
	if m.h < 30 || m.stacked() {
		return 0
	}
	need := m.gridNeeded(m.w-m.panelW()-4) + 4 // box, selected line
	return min(max(6, m.h-2-need), m.h/2)
}

// gridSize is the grid's inner width and height, inside its box.
func (m model) gridSize() (int, int) {
	return m.w - m.panelW() - 4, m.h - 2 /* header+footer */ - m.feedH() - m.panelH() - 2 /* box */ - 1 /* selected line */
}

// ---- update

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.w, m.h = msg.Width, msg.Height
		if m.mode == modeChat {
			m.renderChat()
		}
		return m, nil

	case tea.MouseMsg:
		return m.mouse(msg)

	case titlesMsg:
		m.titles = msg
		return m, nil

	case ctxMsg:
		m.ctx, m.ctxAt, m.ctxLoading = msg, time.Now(), false
		if m.mode == modeChat {
			m.mergeTranscript()
		}
		return m, nil

	case gitMsg:
		m.git[msg.addr] = msg.info
		return m, nil

	case goneTo:
		m.setStatus(msg.msg)
		return m, nil

	case servicesMsg:
		m.scanning = false
		m.servicesAt = time.Now()
		if msg.err == nil {
			m.services = msg.list
		}
		return m, nil

	case chatLoaded:
		if m.mode == modeChat && msg.addr == m.chatSeat.Addr {
			if msg.err != nil {
				m.setStatus("✗ could not read the conversation: " + msg.err.Error())
			} else {
				m.chatBus = msg.msgs
				m.mergeTranscript()
			}
		}
		return m, nil

	case chatSent:
		m.chatSending = false
		m.chatNote = ""
		if msg.err != nil {
			m.setStatus("✗ not sent: " + firstLine(msg.out))
		}
		// What the CLI says about delivery: woken, queued, or not running.
		for _, l := range strings.Split(msg.out, "\n") {
			if strings.HasPrefix(l, "delivery") {
				if i := strings.Index(l, " — "); i >= 0 {
					l = l[i+len(" — "):]
				} else if i := strings.Index(l, ": "); i >= 0 {
					l = l[i+2:]
				}
				m.chatNote = clean(l)
			}
		}
		if m.mode == modeChat {
			return m, loadChat(m.snap.Bus, m.chatSeat.Addr)
		}
		return m, nil

	case tickMsg:
		var cmd tea.Cmd
		if !m.loading {
			if m.snap == nil {
				if m.err != nil && time.Since(m.lastLoad) >= 5*time.Second {
					m.loading = true
					cmd = loadCmd()
				}
			} else if st := ledgerStamp(m.snap.Bus); st != m.stamp || time.Since(m.lastLoad) > 15*time.Second {
				m.loading = true
				cmd = loadCmd()
			}
		}
		if m.mode == modeChat && m.snap != nil && !m.chatSending {
			if st := ledgerStamp(m.snap.Bus); st != m.chatStamp {
				m.chatStamp = st
				cmd = tea.Batch(cmd, loadChat(m.snap.Bus, m.chatSeat.Addr))
			}
		}
		if !m.ctxLoading && m.snap != nil && time.Since(m.ctxAt) > 5*time.Second {
			m.ctxLoading = true
			cmd = tea.Batch(cmd, loadCtxCmd(m.snap.Seats, m.snap.Now))
		}
		if !m.scanning && time.Since(m.servicesAt) > 10*time.Second {
			m.scanning = true
			cmd = tea.Batch(cmd, scanServicesCmd())
		}
		if m.status != "" && time.Since(m.statusAt) > 6*time.Second {
			m.status = ""
		}
		return m, tea.Batch(cmd, tick())

	case snapMsg:
		m.loading = false
		m.lastLoad = time.Now()
		if msg.err != nil {
			m.err = msg.err
			return m, nil
		}
		m.err = nil
		first := m.snap == nil
		m.snap = msg.s
		m.stamp = ledgerStamp(msg.s.Bus)
		for _, e := range msg.s.Recent {
			if _, ok := m.seen[e.ID+e.Kind]; !ok {
				if first {
					m.seen[e.ID+e.Kind] = time.Time{}
				} else {
					m.seen[e.ID+e.Kind] = time.Now()
				}
			}
		}
		m.clamp()
		cmds := []tea.Cmd{m.loadPanelBody()}
		if time.Since(m.titlesAt) > 30*time.Second {
			m.titlesAt = time.Now()
			cmds = append(cmds, loadTitlesCmd(msg.s.Seats))
		}
		return m, tea.Batch(cmds...)

	case actionMsg:
		if msg.err != nil {
			m.setStatus("✗ " + msg.what + ": " + firstLine(msg.out))
		} else {
			m.setStatus("✓ " + msg.what)
		}
		m.loading = true
		return m, loadCmd()

	case showMsg:
		if msg.err != nil {
			reason := firstLine(msg.out)
			if reason == "" {
				reason = msg.err.Error()
			}
			m.bodies[msg.id] = bodyEntry{err: reason}
			return m, nil
		}
		_, body, ok := strings.Cut(msg.out, "\n---\n")
		if !ok {
			body = msg.out
		}
		m.bodies[msg.id] = bodyEntry{text: strings.TrimSpace(body), done: true}
		return m, nil

	case tea.KeyMsg:
		return m.key(msg)
	}
	return m, nil
}

func (m *model) setStatus(s string) { m.status, m.statusAt = s, time.Now() }

func firstLine(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	return clean(s)
}

func (m *model) clamp() {
	tiles, _ := m.tiles()
	if m.cursor[paneAgents] >= len(tiles) {
		m.cursor[paneAgents] = len(tiles) - 1
	}
	if m.cursor[paneAgents] < 0 {
		m.cursor[paneAgents] = 0
	}
	m.fixCursor()
	m.reconcilePanelNeed()
}

// panelNeeds is what the agent in the panel is waiting on you for.
func (m model) panelNeeds() []need { return m.needs()[m.panel.seat.Addr] }

func (m *model) reconcilePanelNeed() {
	if !m.panelOpen() {
		return
	}
	ns := m.panelNeeds()
	if m.panelNeedID != "" {
		for _, n := range ns {
			if n.ID == m.panelNeedID {
				return
			}
		}
		if m.mode == modeConfirm || m.mode == modeReply {
			gone := m.panelNeedID
			if m.mode == modeReply {
				m.input.Blur()
			}
			m.mode = modePanel
			m.setStatus("canceled: " + short(gone) + " is no longer open")
		}
	}
	if len(ns) == 0 {
		m.panelNeedID = ""
		return
	}
	m.panelNeedID = ns[0].ID
}

func (m *model) movePanelNeed(delta int) {
	ns := m.panelNeeds()
	if len(ns) == 0 {
		m.panelNeedID = ""
		return
	}
	idx := 0
	for i, n := range ns {
		if n.ID == m.panelNeedID {
			idx = i
			break
		}
	}
	m.panelNeedID = ns[max(0, min(len(ns)-1, idx+delta))].ID
}

func (m model) selectedNeed() (need, bool) {
	if m.panelNeedID == "" {
		return need{}, false
	}
	for _, n := range m.panelNeeds() {
		if n.ID == m.panelNeedID {
			return n, true
		}
	}
	return need{}, false
}

// loadPanelBody fetches the selected item's full text once, retrying after errors.
func (m *model) loadPanelBody() tea.Cmd {
	if !m.panelOpen() {
		return nil
	}
	n, ok := m.selectedNeed()
	if !ok {
		return nil
	}
	if m.bodies == nil {
		m.bodies = map[string]bodyEntry{}
	}
	if e, have := m.bodies[n.ID]; have && e.err == "" {
		return nil
	}
	m.bodies[n.ID] = bodyEntry{} // in flight
	return showCmd(n.ID)
}

func (m model) openPanel() (tea.Model, tea.Cmd) {
	t, ok := m.selectedTile()
	if !ok {
		return m, nil
	}
	same := m.panelOpen() && m.panel.seat.Addr == t.seat.Addr
	m.panel, m.mode = t, modePanel
	if !same {
		m.panelNeedID = ""
	}
	m.reconcilePanelNeed()
	return m, tea.Batch(m.loadPanelBody(), m.loadGit(t))
}

// loadGit reads an agent's git and PR state, at most once a minute.
func (m model) loadGit(t tile) tea.Cmd {
	if t.peer != "" || t.seat.Cwd == "" {
		return nil
	}
	if g, ok := m.git[t.seat.Addr]; ok && time.Since(g.At) < time.Minute {
		return nil
	}
	return loadGitCmd(t.seat.Addr, t.seat.Cwd)
}

// act runs the keys that go somewhere: its terminal, editor or PR.
func (m model) act(key string, t tile) (tea.Model, tea.Cmd) {
	if t.peer != "" {
		m.setStatus("✗ it runs on " + t.peer + "; go there to open it")
		return m, nil
	}
	switch key {
	case "t":
		m.setStatus("finding its terminal …")
		return m, goToCmd(t.seat)
	case "e":
		if t.seat.Cwd == "" {
			m.setStatus("✗ no folder for this agent")
			return m, nil
		}
		if err := openEditor(t.seat.Cwd); err != nil {
			m.setStatus("✗ editor: " + err.Error())
		} else {
			m.setStatus("✓ opened " + t.seat.Cwd)
		}
		return m, nil
	case "p":
		g, ok := m.git[t.seat.Addr]
		switch {
		case ok && g.PR != nil:
			if err := openURL(g.PR.URL); err != nil {
				m.setStatus("✗ could not open " + g.PR.Kind + " " + g.PR.ref() + ": " + err.Error())
			} else {
				m.setStatus("✓ opened " + g.PR.Kind + " " + g.PR.ref())
			}
		case ok:
			m.setStatus("✗ no PR or MR for " + g.Branch)
		default:
			m.setStatus("reading its branch … press p again")
			return m, m.loadGit(t)
		}
	}
	return m, nil
}

func (m model) mouse(msg tea.MouseMsg) (tea.Model, tea.Cmd) {
	if m.snap == nil || m.mode == modeChat || m.mode == modeHelp {
		return m, nil
	}
	if msg.Action != tea.MouseActionPress {
		return m, nil
	}
	switch msg.Button {
	case tea.MouseButtonWheelUp:
		m.moveGrid(0, -1, m.gridW())
		return m, nil
	case tea.MouseButtonWheelDown:
		m.moveGrid(0, 1, m.gridW())
		return m, nil
	case tea.MouseButtonLeft:
	default:
		return m, nil
	}
	gw, gh := m.gridSize()
	// Grid content starts below the header (1) and box border (1), right of
	// the border and padding (2).
	if msg.Y-2 >= gh || msg.X-2 >= gw {
		return m, nil // outside the agents pane
	}
	if i := m.tileAt(gw, gh, msg.X-2, msg.Y-2); i >= 0 {
		m.cursor[paneAgents] = i
		if m.mode == modeReply || m.mode == modeConfirm {
			m.input.Blur()
		}
		return m.openPanel()
	}
	return m, nil
}

func (m model) gridW() int { w, _ := m.gridSize(); return w }

func (m model) key(k tea.KeyMsg) (tea.Model, tea.Cmd) {
	switch m.mode {
	case modeSearch:
		return m.searchKey(k)
	case modeOpen:
		return m.openKey(k)
	case modeChat:
		return m.chatKey(k)
	case modeHelp:
		m.mode = modeNormal
		return m, nil
	case modeConfirm:
		m.mode = modePanel
		n, ok := m.selectedNeed()
		if !ok {
			m.setStatus("canceled: item is no longer open")
			return m, nil
		}
		switch k.String() {
		case "y", "d":
			return m, actionCmd("closed "+short(n.ID)+" (done)", "resolve", n.ID, "--reason", "done")
		case "c":
			return m, actionCmd("closed "+short(n.ID)+" (canceled)", "resolve", n.ID, "--reason", "canceled")
		case "n":
			return m, actionCmd("closed "+short(n.ID)+" (denied)", "resolve", n.ID, "--reason", "denied")
		}
		m.setStatus("not closed")
		return m, nil
	case modeReply:
		switch k.String() {
		case "esc":
			m.mode = modePanel
			m.input.Blur()
			return m, nil
		case "enter":
			v := strings.TrimSpace(m.input.Value())
			m.mode = modePanel
			m.input.Blur()
			n, ok := m.selectedNeed()
			if !ok {
				m.setStatus("canceled: item is no longer open")
				return m, nil
			}
			if v == "" {
				m.setStatus("empty reply, not sent")
				return m, nil
			}
			return m, actionCmd("replied to "+short(n.ID), "reply", n.ID, "-m", v)
		}
		var cmd tea.Cmd
		m.input, cmd = m.input.Update(k)
		return m, cmd
	case modePanel:
		switch k.String() {
		case "esc", "q":
			m.mode = modeNormal
			return m, nil
		case "up", "k":
			m.movePanelNeed(-1)
			return m, m.loadPanelBody()
		case "down", "j":
			m.movePanelNeed(1)
			return m, m.loadPanelBody()
		case "r":
			if n, ok := m.selectedNeed(); ok {
				m.panelNeedID, m.mode = n.ID, modeReply
				m.input.Placeholder = "your answer · enter sends and closes it · esc cancels"
				m.input.SetValue("")
				m.input.Width = m.panelW() - 6
				m.input.Focus()
				return m, textinput.Blink
			}
			return m, nil
		case "x":
			if n, ok := m.selectedNeed(); ok {
				m.panelNeedID, m.mode = n.ID, modeConfirm
			}
			return m, nil
		case "c", "enter":
			return m, m.openChat(m.panel.seat, m.panel.peer)
		case "o":
			return m.startOpen(m.panel)
		case "t", "e", "p":
			return m.act(k.String(), m.panel)
		case "ctrl+r":
			m.loading = true
			return m, tea.Batch(loadCmd(), m.loadPanelBody())
		case "left", "right", "h", "l":
			// Fall through to the grid: move and follow with the panel.
		default:
			return m, nil
		}
	}

	switch k.String() {
	case "q", "ctrl+c":
		return m, tea.Quit
	case "/":
		return m.startSearch()
	case "esc":
		if m.query != "" {
			m.query = ""
			m.cursor[paneAgents] = 0
		}
	case "?":
		m.mode = modeHelp
	case "g":
		m.view = (m.view + 1) % viewCount
		m.fixCursor()
	case "z":
		m.showIdle = !m.showIdle
		m.fixCursor()
	case "n":
		return m.nextNeed()
	case "left", "h":
		m.moveGrid(-1, 0, m.gridW())
	case "right", "l":
		m.moveGrid(1, 0, m.gridW())
	case "up", "k":
		m.moveGrid(0, -1, m.gridW())
	case "down", "j":
		m.moveGrid(0, 1, m.gridW())
	case "ctrl+r":
		m.loading = true
		return m, loadCmd()
	case "c":
		if t, ok := m.selectedTile(); ok {
			return m, m.openChat(t.seat, t.peer)
		}
	case "enter", " ":
		return m.openPanel()
	case "o":
		if t, ok := m.selectedTile(); ok {
			mm, openCmd := m.openPanel()
			mm2, startCmd := mm.(model).startOpen(t)
			return mm2, tea.Batch(openCmd, startCmd)
		}
	case "t", "e", "p":
		if t, ok := m.selectedTile(); ok {
			return m.act(k.String(), t)
		}
	}
	if m.mode == modePanel {
		return m.openPanel() // the panel follows the selection
	}
	return m, nil
}

func matchCount(n int) string {
	if n == 1 {
		return "1 match"
	}
	return fmt.Sprintf("%d matches", n)
}

func plural(n int, word string) string {
	if n == 1 {
		return "1 " + word
	}
	return fmt.Sprintf("%d %ss", n, word)
}

func short(id string) string {
	if i := strings.LastIndexByte(id, '-'); i >= 0 && i+1 < len(id) {
		return id[i+1:]
	}
	return id
}

// ---- view

var (
	cAccent = lipgloss.AdaptiveColor{Light: "#5B4BDB", Dark: "#A99BFF"}
	cDim    = lipgloss.AdaptiveColor{Light: "#8A8A8A", Dark: "#6C6C6C"}
	cText   = lipgloss.AdaptiveColor{Light: "#1F1F1F", Dark: "#E4E4E4"}
	cWarn   = lipgloss.AdaptiveColor{Light: "#B25E00", Dark: "#F2A65A"}
	cBad    = lipgloss.AdaptiveColor{Light: "#C22F2F", Dark: "#FF7A7A"}
	cGood   = lipgloss.AdaptiveColor{Light: "#1E8A4C", Dark: "#5CD68D"}
	cSel    = lipgloss.AdaptiveColor{Light: "#ECE9FF", Dark: "#2E2A4A"}

	sDim    = lipgloss.NewStyle().Foreground(cDim)
	sText   = lipgloss.NewStyle().Foreground(cText)
	sAccent = lipgloss.NewStyle().Foreground(cAccent).Bold(true)
	sHeader = lipgloss.NewStyle().Foreground(cDim).Bold(true)
	sSel    = lipgloss.NewStyle().Background(cSel).Foreground(cText).Bold(true)
)

var toolColor = map[string]string{
	"claude": "#D97757", "codex": "#10A37F", "opencode": "#F2C94C",
	"grok": "#9AA0A6", "shell": "#8A8A8A", "lead": "#A99BFF",
}

func colorFor(s Seat) lipgloss.Color {
	if s.Avatar.Color != "" {
		return lipgloss.Color(s.Avatar.Color)
	}
	if c, ok := toolColor[s.Tool]; ok {
		return lipgloss.Color(c)
	}
	return lipgloss.Color("#9AA0A6")
}

func kindStyle(k string) lipgloss.Style {
	switch k {
	case "needs-you", "question", "blocked":
		return lipgloss.NewStyle().Foreground(cBad).Bold(true)
	case "wake-failed", "needs-review", "orphaned", "unfiled":
		return lipgloss.NewStyle().Foreground(cWarn)
	case "handoff":
		return lipgloss.NewStyle().Foreground(cAccent)
	case "merged", "done":
		return lipgloss.NewStyle().Foreground(cGood)
	}
	return sDim
}

func fit(s string, w int) string {
	if w <= 0 {
		return ""
	}
	s = ansi.Truncate(s, w, "…")
	if pad := w - ansi.StringWidth(s); pad > 0 {
		s += strings.Repeat(" ", pad)
	}
	return s
}

func (m model) View() string {
	if m.w == 0 {
		return ""
	}
	if m.snap == nil {
		msg := "reading the bus …"
		if m.err != nil {
			msg = "could not read the bus: " + m.err.Error() +
				"\n\nIs agent-bus on your PATH? (" + cli() + ")" +
				"\n\nretrying automatically · ctrl+r retry now · q quit"
		}
		return lipgloss.Place(m.w, m.h, lipgloss.Center, lipgloss.Center, msg)
	}
	switch m.mode {
	case modeHelp:
		return m.helpView()
	case modeChat:
		return m.chatScreen()
	}

	gw, gh := m.gridSize()
	pw := m.panelW()
	agents := m.gridBody(gw, gh) + "\n" + m.selectedLine(gw)
	title := []string{"AGENTS · by team", "AGENTS · graph", "AGENTS · bots by lane"}[m.view] + "  (g: switch view)"
	body := m.box(title, agents, m.w-pw, gh+3, m.mode == modeNormal)
	if pw > 0 {
		body = lipgloss.JoinHorizontal(lipgloss.Top, body, m.panelView(pw, gh+3))
	}
	if ph := m.panelH(); ph > 0 {
		body = lipgloss.JoinVertical(lipgloss.Left, body, m.panelView(m.w, ph))
	}
	parts := []string{m.headerView(), body}
	if fh := m.feedH(); fh > 0 {
		parts = append(parts, m.box("LIVE", m.feedBody(m.w-4, fh-2), m.w, fh, false))
	}
	parts = append(parts, m.footerView())
	return lipgloss.JoinVertical(lipgloss.Left, parts...)
}

func (m model) box(title, body string, w, h int, focus bool) string {
	bc := cDim
	if focus {
		bc = cAccent
	}
	st := lipgloss.NewStyle().Border(lipgloss.RoundedBorder()).BorderForeground(bc).
		Width(w-2).Height(h-2).MaxHeight(h).Padding(0, 1)
	out := st.Render(body)
	// Title into the top border.
	t := " " + title + " "
	ts := sHeader
	if focus {
		ts = sAccent
	}
	lines := strings.SplitN(out, "\n", 2)
	if len(lines) == 2 && w > len(t)+4 {
		top := lipgloss.NewStyle().Foreground(bc).Render("╭─") + ts.Render(t) +
			lipgloss.NewStyle().Foreground(bc).Render(strings.Repeat("─", max(0, w-ansi.StringWidth(t)-3))+"╮")
		out = top + "\n" + lines[1]
	}
	return out
}

func (m model) headerView() string {
	host, _ := os.Hostname()
	host = strings.TrimSuffix(strings.SplitN(host, ".", 2)[0], ".local")
	tiles, _ := m.tiles()
	agents := 0
	for _, t := range tiles {
		if !t.gone {
			agents++
		}
	}
	left := sAccent.Render(" agent-bus") + sDim.Render(" · "+host)
	needs := m.needsCount()
	parts := []string{plural(agents, "agent")}
	if needs > 0 {
		parts = append(parts, lipgloss.NewStyle().Foreground(cBad).Bold(true).Render(fmt.Sprintf("%d need you", needs)))
	} else {
		parts = append(parts, lipgloss.NewStyle().Foreground(cGood).Render("nothing needs you"))
	}
	if n := m.tidyCount(); n > 0 {
		parts = append(parts, sDim.Render(fmt.Sprintf("%d to tidy (agent-bus attention)", n)))
	}
	if len(m.snap.Peers) > 0 {
		var names []string
		for _, p := range m.snap.Peers {
			names = append(names, p.Name)
		}
		parts = append(parts, "linked: "+strings.Join(names, ", "))
	}
	spin := " "
	if m.loading {
		spin = "↻"
	}
	right := strings.Join(parts, sDim.Render(" · ")) + " " + sDim.Render(spin) + " "
	gap := m.w - ansi.StringWidth(left) - ansi.StringWidth(right)
	if gap < 1 {
		return fit(left, m.w)
	}
	return left + strings.Repeat(" ", gap) + right
}

func (m model) feedBody(w, h int) string {
	if len(m.snap.Recent) == 0 {
		return sDim.Render("quiet")
	}
	var b []string
	sel := ""
	if t, ok := m.selectedTile(); ok {
		sel = t.seat.Addr
	}
	for _, e := range m.snap.Recent {
		if len(b) >= h {
			break
		}
		t := time.Unix(e.Epoch, 0).Format("15:04")
		var what string
		switch e.Kind {
		case "msg":
			arrow := clean(e.From) + " → " + clean(e.To)
			st := e.State
			if e.Close != "" {
				st = "closed " + e.Close
			}
			what = arrow + "  " + kindStyle(e.State).Render(st) + "  " + clean(e.Subject)
		case "resolve":
			what = clean(e.From) + "  " + lipgloss.NewStyle().Foreground(cGood).Render("closed "+e.Reason) + "  " + clean(e.Subject)
		case "delivery":
			what = "→ " + clean(e.To) + "  " + sDim.Render(e.Status+" via "+e.Transport) + "  " + clean(e.Subject)
		case "decision":
			what = clean(e.From) + "  " + sAccent.Render("decided") + "  " + clean(e.Subject)
		default:
			what = clean(e.From) + "  " + e.Kind + "  " + clean(e.Subject)
		}
		mark := "  "
		if at := m.seen[e.ID+e.Kind]; !at.IsZero() && time.Since(at) < 20*time.Second {
			mark = sAccent.Render("•") + " "
		}
		if sel != "" && (e.From == sel || e.To == sel || m.resolve(e.To) == sel) {
			mark = sAccent.Render("▸") + " "
		}
		line := mark + sDim.Render(t) + "  " + fit(what, w-9)
		b = append(b, line)
	}
	return strings.Join(b, "\n")
}

func (m model) footerView() string {
	if m.status != "" {
		st := sText
		if strings.HasPrefix(m.status, "✗") {
			st = lipgloss.NewStyle().Foreground(cBad)
		} else if strings.HasPrefix(m.status, "✓") {
			st = lipgloss.NewStyle().Foreground(cGood)
		}
		return st.Render(fit(" "+m.status, m.w))
	}
	if m.err != nil {
		return lipgloss.NewStyle().Foreground(cBad).Render(fit(" refresh failed: "+m.err.Error(), m.w))
	}
	keys := []string{"↑↓ pick", "enter: details", "t: its terminal", "e: editor", "p: PR/MR", "c: timeline & chat", "n: next needing you", "z: idle", "g: view", "/: search", "?: help"}
	if m.query != "" {
		keys = append([]string{sAccent.Render("/" + m.query), "esc: clear"}, keys[1:]...)
	}
	switch m.mode {
	case modeSearch:
		tiles, _ := m.tiles()
		return " " + sAccent.Render("/") + m.input.View() + sDim.Render(fmt.Sprintf("  %s · arrows move · enter opens · esc clears", matchCount(len(tiles))))
	case modeOpen:
		keys = []string{"↑↓ or number: pick", "enter: open", "esc: back"}
	case modePanel:
		keys = []string{"t its terminal", "e editor", "p PR/MR", "c timeline & chat", "o open in…", "r answer", "x close", "↑↓ item", "esc back"}
	case modeReply:
		keys = []string{"enter sends and closes it", "esc cancels"}
	case modeConfirm:
		keys = []string{"y done", "c canceled", "n denied", "any other key keeps it"}
	}
	return sDim.Render(fit(" "+strings.Join(keys, " · "), m.w))
}

func (m model) helpView() string {
	lines := []string{
		sAccent.Render("agent-bus tui"),
		"",
		"A live view of the bus. It refreshes whenever the ledger changes.",
		"Actions run agent-bus as you (@lead).",
		"",
		"  arrows / click   pick an agent",
		"  n                jump to the next agent waiting on you, and open it",
		"  z                show or fold agents idle over 90 minutes",
		"  g                switch view: by team (default) · graph · bots by lane",
		"",
		"  By team: a PM's team holds the agents on its lane and on the tickets",
		"  its focus names; then one group per lane or ticket; then the rest by",
		"  repo. Seen: green under 10m, plain under 90m, dim beyond. msgs 2h:",
		"  messages it sent or got, in 15-minute bars.",
		"  Graph: a solid line means they messaged; dotted, same lane or ticket.",
		"  enter            open what it needs from you",
		"  /                search: name, focus, ticket, branch, port (fuzzy)",
		"  t                go to its terminal: the tmux pane or app it runs in",
		"  e                open its folder in your editor ($AGENT_BUS_EDITOR, else Zed)",
		"  p                open its branch's merge request (GitLab, via glab) or pull request (GitHub, via gh)",
		"  c                its timeline: what it was asked and said, its messages",
		"                   with other sessions and on the bus; message it from there",
		"  o                everything else: Finder, other apps, its ports in a browser",
		"",
		"  State: ● working · ◆ a tool pending for a while (a permission prompt?)",
		"         ✓ done, at its prompt. Read from its session transcript.",
		"  Context: how full its context window is, from the tokens its last turn",
		"  sent. The window is 1M if it ever went past 200k, else 200k (a guess,",
		"  marked ?); set AGENT_BUS_CONTEXT_WINDOW to fix it.",
		"",
		"  in the panel:  ↑↓ item · r answer (and close) · x close · c chat",
		"",
		"  A red badge counts what an agent is waiting on you for.",
		"  Dim rows and bots have been idle a while; \"not running\" ones have exited",
		"  but still have something waiting on you.",
		"",
		"  ctrl+r refresh · q quit",
		"",
		sDim.Render("any key to go back"),
	}
	return lipgloss.Place(m.w, m.h, lipgloss.Center, lipgloss.Center,
		lipgloss.NewStyle().Border(lipgloss.RoundedBorder()).BorderForeground(cAccent).Padding(1, 3).Render(strings.Join(lines, "\n")))
}

// renderShow turns `agent-bus show` output (a JSON header line, ---, the
// body, then any thread) into something readable.
func renderShow(out string, w int) string {
	head, rest, ok := strings.Cut(out, "\n---\n")
	var h map[string]any
	if !ok || !strings.HasPrefix(strings.TrimSpace(head), "{") || json.Unmarshal([]byte(head), &h) != nil {
		return wrap(clean2(out), w)
	}
	str := func(k string) string { v, _ := h[k].(string); return clean(v) }
	var lines []string
	add := func(label, v string) {
		if v != "" {
			lines = append(lines, sDim.Render(fmt.Sprintf("%-8s", label))+" "+v)
		}
	}
	state := str("state")
	if c := str("close"); c != "" {
		state += sDim.Render("  (closes its parent: " + c + ")")
	}
	add("from", lipgloss.NewStyle().Bold(true).Render(str("from"))+sDim.Render("  →  ")+lipgloss.NewStyle().Bold(true).Render(str("to")))
	add("state", kindStyle(str("state")).Render(str("state"))+strings.TrimPrefix(state, str("state")))
	if e, ok := h["epoch"].(float64); ok {
		add("sent", time.Unix(int64(e), 0).Format("Mon Jan 2 15:04")+sDim.Render("  ("+ago(0, int64(e))+" ago)"))
	}
	where := str("repo")
	if b := str("branch"); b != "" {
		where += " · " + b
	}
	add("where", where)
	add("re", str("re"))
	if t, ok := h["touched"].([]any); ok && len(t) > 0 {
		var fs []string
		for _, f := range t {
			if s, ok := f.(string); ok {
				fs = append(fs, clean(s))
			}
		}
		add("touched", strings.Join(fs, ", "))
	}
	add("id", sDim.Render(str("id")))
	return strings.Join(lines, "\n") + "\n\n" + sDim.Render(strings.Repeat("─", min(w, 60))) + "\n\n" + wrap(clean2(strings.TrimSpace(rest)), w)
}

// clean2 keeps newlines (for show output) but strips other control characters.
func clean2(s string) string {
	var out []string
	for _, l := range strings.Split(s, "\n") {
		out = append(out, clean(l))
	}
	return strings.Join(out, "\n")
}

func wrap(s string, w int) string {
	if w < 20 {
		return s
	}
	return lipgloss.NewStyle().Width(w).Render(s)
}

func main() {
	for _, a := range os.Args[1:] {
		switch a {
		case "--version", "version":
			fmt.Println("agent-bus-tui", version)
			return
		case "-h", "--help", "help":
			fmt.Println("usage: agent-bus tui\n\nA live view of your agents, here and on linked Macs: what each needs from you, and a chat with any of them.\nKeys: ? in the app.")
			return
		}
	}
	p := tea.NewProgram(newModel(), tea.WithAltScreen(), tea.WithMouseCellMotion())
	if _, err := p.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "agent-bus tui:", err)
		os.Exit(1)
	}
}
