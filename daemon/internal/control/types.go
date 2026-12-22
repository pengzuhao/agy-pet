package control

import (
	"context"
	"time"
)

const (
	ActionOpenApp     = "open_app"
	ActionCloseApp    = "close_app"
	ActionCloseTab    = "close_tab"
	ActionOpenURL     = "open_url"
	ActionWebSearch   = "web_search"
	ActionSendMessage = "send_message"

	// Peekaboo-backed general desktop control actions (opt-in via ControlPeekabooEnabled).
	ActionDesktopList   = "desktop_list"
	ActionDesktopSee    = "desktop_see"
	ActionDesktopClick  = "desktop_click"
	ActionDesktopType   = "desktop_type"
	ActionDesktopHotkey = "desktop_hotkey"
	ActionDesktopMenu   = "desktop_menu"

	// Policy keys for Peekaboo read vs write gating.
	PolicyKeyDesktopRead = "desktop_read"
	PolicyKeyDesktopAct  = "desktop_act"

	PolicyAllow   = "allow"
	PolicyConfirm = "confirm"
	PolicyDeny    = "deny"

	RiskLow    = "low"
	RiskMedium = "medium"
	RiskHigh   = "high"

	ApprovalAgentID   = "mac_control"
	ApprovalAgentName = "电脑控制"
)

// AllActionTypes returns all supported computer control action identifiers in display order.
func AllActionTypes() []string {
	return []string{
		ActionOpenApp,
		ActionCloseApp,
		ActionCloseTab,
		ActionOpenURL,
		ActionWebSearch,
		ActionSendMessage,
	}
}

// ValidActionType reports whether t is one of the supported control action types.
func ValidActionType(t string) bool {
	switch t {
	case ActionOpenApp, ActionCloseApp, ActionCloseTab, ActionOpenURL, ActionWebSearch, ActionSendMessage:
		return true
	default:
		return false
	}
}

// ValidPolicy reports whether p is one of allow | confirm | deny.
func ValidPolicy(p string) bool {
	switch p {
	case PolicyAllow, PolicyConfirm, PolicyDeny:
		return true
	default:
		return false
	}
}

// Action describes a single structured macOS computer control instruction.
type Action struct {
	Type      string `json:"type"`
	App       string `json:"app,omitempty"`
	Tab       string `json:"tab,omitempty"` // Optional title/URL keyword for close_tab; empty closes current tab
	URL       string `json:"url,omitempty"`
	Query     string `json:"query,omitempty"`
	Engine    string `json:"engine,omitempty"` // google | bing | baidu | github
	Recipient string `json:"recipient,omitempty"`
	Message   string `json:"message,omitempty"`
	Source    string `json:"source,omitempty"` // voice | api | local
}

// Evaluation is the security policy verdict for a candidate Action.
type Evaluation struct {
	Decision        string   // allow | confirm | deny
	Risk            string   // low | medium | high
	Reason          string
	Summary         string
	Detail          string   // Shown in approval card preview box
	ToolName        string   // e.g. control_send_message
	TargetApp       string   // Resolved macOS app name when applicable
	TargetURL       string   // Normalized URL when applicable
	AllowedBrowsers []string // Allowed canonical browser names for implicit close_tab lookup
	ContactNote     string   // Optional homophone/pinyin contact resolution note (no private message body)
}

// ExecOutcome holds the low-level OS execution result.
type ExecOutcome struct {
	Message        string `json:"message"`
	PermissionHint string `json:"permissionHint,omitempty"`
}

// ExecutionResult is returned by POST /api/control/execute and logged by the server.
type ExecutionResult struct {
	OK                   bool   `json:"ok"`
	Action               Action `json:"action"`
	Decision             string `json:"decision"`
	Risk                 string `json:"risk"`
	Summary              string `json:"summary"`
	Message              string `json:"message,omitempty"`
	RequiresConfirmation bool   `json:"requiresConfirmation,omitempty"`
	ApprovalRequestID    string `json:"approvalRequestId,omitempty"`
	Denied               bool               `json:"denied,omitempty"`
	Error                string             `json:"error,omitempty"`
	PermissionHint       string             `json:"permissionHint,omitempty"`
	RecipientResolution  *ContactResolution `json:"recipientResolution,omitempty"`
}

// AuditEntry records one attempted control action (with message content safely redacted).
type AuditEntry struct {
	ID        string    `json:"id"`
	Timestamp time.Time `json:"timestamp"`
	Source    string    `json:"source"`
	Action    string    `json:"action"`
	Target    string    `json:"target"`
	Decision  string    `json:"decision"` // allow | confirmed | denied | timeout | blocked | failed
	Risk      string    `json:"risk"`
	OK        bool      `json:"ok"`
	Detail    string    `json:"detail,omitempty"`
	Error     string    `json:"error,omitempty"`
}

// PermissionItem describes readiness of one macOS TCC permission required by control actions.
type PermissionItem struct {
	Key     string `json:"key"`
	Label   string `json:"label"`
	Status  string `json:"status"` // granted | denied | unknown | unsupported
	Hint    string `json:"hint,omitempty"`
}

// PermissionReport summarizes on-demand macOS permission probes.
type PermissionReport struct {
	Platform    string           `json:"platform"`
	Supported   bool             `json:"supported"`
	CheckedAt   time.Time        `json:"checkedAt"`
	Items       []PermissionItem `json:"items"`
	SummaryText string           `json:"summaryText"`
}

// DesktopRequest describes one policy-gated Peekaboo desktop automation action.
type DesktopRequest struct {
	Action     string `json:"action"` // desktop_list | desktop_see | desktop_click | desktop_type | desktop_hotkey | desktop_menu
	Scope      string `json:"scope,omitempty"`      // apps | windows | screens | menus (for desktop_list)
	App        string `json:"app,omitempty"`        // optional target app (required for menus / menu)
	Annotate   *bool  `json:"annotate,omitempty"`   // desktop_see: default true
	ElementID  string `json:"elementId,omitempty"`  // desktop_click: Peekaboo element id (e.g. B1)
	Query      string `json:"query,omitempty"`      // desktop_click: fuzzy element label/query
	Coords     string `json:"coords,omitempty"`     // desktop_click: "x,y"
	SnapshotID string `json:"snapshotId,omitempty"` // optional snapshot id from desktop_see
	Text       string `json:"text,omitempty"`       // desktop_type: input text (redacted in audit log)
	Clear      bool   `json:"clear,omitempty"`      // desktop_type: clear field before typing
	Keys       string `json:"keys,omitempty"`       // desktop_hotkey: comma-separated keys e.g. "cmd,shift,t"
	MenuPath   string `json:"menuPath,omitempty"`   // desktop_menu: e.g. "File > New Tab" or item label
	Source     string `json:"source,omitempty"`     // mcp | api
}

// DesktopExecOutcome holds the bounded output of one Peekaboo CLI invocation.
type DesktopExecOutcome struct {
	Message        string `json:"message"`
	Output         string `json:"output,omitempty"`
	Truncated      bool   `json:"truncated,omitempty"`
	PermissionHint string `json:"permissionHint,omitempty"`
}

// DesktopExecutionResult is returned synchronously by POST /api/control/desktop/execute.
type DesktopExecutionResult struct {
	OK             bool   `json:"ok"`
	Action         string `json:"action"`
	Decision       string `json:"decision"`
	Risk           string `json:"risk"`
	Summary        string `json:"summary"`
	Message        string `json:"message,omitempty"`
	Output         string `json:"output,omitempty"`
	Truncated      bool   `json:"truncated,omitempty"`
	Denied         bool   `json:"denied,omitempty"`
	TimedOut       bool   `json:"timedOut,omitempty"`
	Error          string `json:"error,omitempty"`
	PermissionHint string `json:"permissionHint,omitempty"`
}

// DesktopExecutor runs validated Peekaboo CLI commands and probes Peekaboo installation/permissions.
type DesktopExecutor interface {
	ExecuteDesktop(ctx context.Context, req DesktopRequest, eval Evaluation) (DesktopExecOutcome, error)
	PeekabooStatus() PermissionItem
}

// Executor executes validated macOS control actions and probes permissions.
type Executor interface {
	Execute(action Action, eval Evaluation, autoSend bool) (ExecOutcome, error)
	CheckPermissions() PermissionReport
}
