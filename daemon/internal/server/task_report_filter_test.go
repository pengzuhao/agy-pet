package server

import (
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

func TestEphemeralTempProbeHooksAreSilentlyIgnored(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set taskReportMode=all failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	tempDirs := []string{"/tmp", "/private/tmp", os.TempDir()}
	for i, dir := range tempDirs {
		convID := "tmp-probe-" + string(rune('a'+i))
		cwdJSON, _ := json.Marshal(dir)

		respStart, err := h.client.Post(h.baseURL+"/api/hooks/SessionStart", "application/json",
			strings.NewReader(`{"conversationId":"`+convID+`","cwd":`+string(cwdJSON)+`,"lastUserInput":"reply ok"}`))
		if err != nil || respStart.StatusCode != http.StatusOK {
			t.Fatalf("SessionStart for %s failed: err=%v resp=%v", dir, err, respStart)
		}
		respStart.Body.Close()

		respPre, err := h.client.Post(h.baseURL+"/api/hooks/PreToolUse", "application/json",
			strings.NewReader(`{"conversationId":"`+convID+`","cwd":`+string(cwdJSON)+`,"toolCall":{"id":"t1","name":"run_command"}}`))
		if err != nil || respPre.StatusCode != http.StatusOK {
			t.Fatalf("PreToolUse for %s failed: err=%v resp=%v", dir, err, respPre)
		}
		var preOut map[string]any
		_ = json.NewDecoder(respPre.Body).Decode(&preOut)
		respPre.Body.Close()
		if preOut["decision"] != "allow" {
			t.Fatalf("expected PreToolUse allow for %s, got %+v", dir, preOut)
		}

		respStop, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json",
			strings.NewReader(`{"conversationId":"`+convID+`","cwd":`+string(cwdJSON)+`,"lastUserInput":"reply ok"}`))
		if err != nil || respStop.StatusCode != http.StatusOK {
			t.Fatalf("Stop for %s failed: err=%v resp=%v", dir, err, respStop)
		}
		respStop.Body.Close()
	}

	// SessionStart with /tmp followed by Stop with empty cwd must STILL be ignored.
	respStartMissing, err := h.client.Post(h.baseURL+"/api/hooks/SessionStart", "application/json",
		strings.NewReader(`{"conversationId":"tmp-probe-missing-cwd","cwd":"/tmp","lastUserInput":"check color"}`))
	if err != nil || respStartMissing.StatusCode != http.StatusOK {
		t.Fatalf("SessionStart missing cwd case failed: err=%v resp=%v", err, respStartMissing)
	}
	respStartMissing.Body.Close()

	respStopMissing, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json",
		strings.NewReader(`{"conversationId":"tmp-probe-missing-cwd","cwd":"","lastUserInput":"check color"}`))
	if err != nil || respStopMissing.StatusCode != http.StatusOK {
		t.Fatalf("Stop missing cwd case failed: err=%v resp=%v", err, respStopMissing)
	}
	respStopMissing.Body.Close()

	// External agent (Claude) hooks in /tmp: PreToolUse allows, Stop ignored.
	respClaudePre, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/PreToolUse", "application/json",
		strings.NewReader(`{"session_id":"claude-tmp-1","cwd":"/tmp","tool_name":"Bash"}`))
	if err != nil || respClaudePre.StatusCode != http.StatusOK {
		t.Fatalf("Claude PreToolUse failed: err=%v resp=%v", err, respClaudePre)
	}
	var claudePreOut map[string]any
	_ = json.NewDecoder(respClaudePre.Body).Decode(&claudePreOut)
	respClaudePre.Body.Close()
	if claudePreOut["permissionDecision"] != "allow" && claudePreOut["decision"] != "allow" {
		if hso, ok := claudePreOut["hookSpecificOutput"].(map[string]any); !ok || hso["permissionDecision"] != "allow" {
			t.Fatalf("expected Claude PreToolUse allow, got %+v", claudePreOut)
		}
	}

	respClaudeStop, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/Stop", "application/json",
		strings.NewReader(`{"session_id":"claude-tmp-1","cwd":"/tmp","last_assistant_message":"ok"}`))
	if err != nil || respClaudeStop.StatusCode != http.StatusOK {
		t.Fatalf("Claude Stop failed: err=%v resp=%v", err, respClaudeStop)
	}
	var claudeStopOut map[string]any
	_ = json.NewDecoder(respClaudeStop.Body).Decode(&claudeStopOut)
	respClaudeStop.Body.Close()
	if ignored, _ := claudeStopOut["ignored"].(bool); !ignored {
		t.Fatalf("expected Claude /tmp Stop to return ignored=true, got %+v", claudeStopOut)
	}

	quietDeadline := time.After(350 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "bubble" || ev.Type == "audio_play" {
				t.Fatalf("ephemeral /tmp probe must NOT emit %s, got %s", ev.Type, string(ev.Data))
			}
		case <-quietDeadline:
			goto verifyStateClean
		}
	}

verifyStateClean:
	snap := h.machine.Snapshot()
	if len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected no active sessions from /tmp probes, got %+v", snap.ActiveSessions)
	}
	if len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected no completed tasks from /tmp probes, got %+v", snap.CompletedTasks)
	}

	// Subdirectory under /tmp (e.g. /tmp/ws/real-project) must NOT be ignored.
	respRealStop, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json",
		strings.NewReader(`{"conversationId":"real-project-conv","cwd":"/tmp/ws/real-project","lastUserInput":"run unit tests"}`))
	if err != nil || respRealStop.StatusCode != http.StatusOK {
		t.Fatalf("Stop for real-project failed: err=%v resp=%v", err, respRealStop)
	}
	respRealStop.Body.Close()

	// Explicit voice-dispatched task in /tmp must NOT be ignored.
	h.srv.trackDispatchedTask("dispatched-tmp-conv", "quick check", "dispatch_app")
	respDispStop, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json",
		strings.NewReader(`{"conversationId":"dispatched-tmp-conv","cwd":"/tmp","lastUserInput":"quick check"}`))
	if err != nil || respDispStop.StatusCode != http.StatusOK {
		t.Fatalf("Stop for dispatched-tmp-conv failed: err=%v resp=%v", err, respDispStop)
	}
	respDispStop.Body.Close()

	snapAfter := h.machine.Snapshot()
	foundReal := false
	foundDispatched := false
	for _, ct := range snapAfter.CompletedTasks {
		if ct.ConversationID == "real-project-conv" {
			foundReal = true
		}
		if ct.ConversationID == "dispatched-tmp-conv" {
			foundDispatched = true
		}
	}
	if !foundReal {
		t.Fatalf("expected /tmp/ws/real-project Stop NOT to be ignored, completedTasks=%+v", snapAfter.CompletedTasks)
	}
	if !foundDispatched {
		t.Fatalf("expected dispatched /tmp Stop NOT to be ignored, completedTasks=%+v", snapAfter.CompletedTasks)
	}
}

func TestResolveTaskReportSourceReadableTitle(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. Long Chinese/English prompt (40-70 runes) must NOT be cut at 23 runes.
	longPrompt := "帮我排查 agy-pet 任务播报里 sessionTitle 被过早截断成二十三个字符的 Bug 并补齐单测"
	srcLong := h.srv.resolveTaskReportSource("title-long-1", "/Users/dev/agy-pet", "Antigravity", longPrompt)
	if srcLong.SessionTitle != longPrompt {
		t.Fatalf("expected full long prompt preserved, got %q", srcLong.SessionTitle)
	}
	if srcLong.ProjectName != "agy-pet" {
		t.Fatalf("expected projectName agy-pet, got %q", srcLong.ProjectName)
	}

	// 2. Leading filesystem path stripped when text remains.
	pathPrefixed := "/Users/penghao/Desktop/devops/mymacs/agy-pet 我需要宠物能使用摄像头或截取当前屏幕截图"
	srcStripped := h.srv.resolveTaskReportSource("title-strip-1", "/Users/penghao/Desktop/devops/mymacs/agy-pet", "Antigravity", pathPrefixed)
	wantStripped := "我需要宠物能使用摄像头或截取当前屏幕截图"
	if srcStripped.SessionTitle != wantStripped {
		t.Fatalf("expected leading path stripped to %q, got %q", wantStripped, srcStripped.SessionTitle)
	}

	// 3. Prompt that is ONLY a path stays intact.
	onlyPath := "/Users/penghao/Desktop/foo"
	srcOnlyPath := h.srv.resolveTaskReportSource("title-onlypath-1", "/Users/dev/bar", "Antigravity", onlyPath)
	if srcOnlyPath.SessionTitle != onlyPath {
		t.Fatalf("expected path-only prompt preserved as %q, got %q", onlyPath, srcOnlyPath.SessionTitle)
	}

	// 4. Prompt >80 runes caps cleanly at <=80 runes + "…".
	veryLong := strings.Repeat("排查日志异常并修复", 15) // 135 runes
	srcCapped := h.srv.resolveTaskReportSource("title-cap-1", "/Users/dev/ops", "Antigravity", veryLong)
	if !strings.HasSuffix(srcCapped.SessionTitle, "…") {
		t.Fatalf("expected >80 rune title to end with ellipsis, got %q", srcCapped.SessionTitle)
	}
	trimmedCap := strings.TrimSuffix(srcCapped.SessionTitle, "…")
	if gotLen := len([]rune(trimmedCap)); gotLen > 80 || gotLen == 0 {
		t.Fatalf("expected truncated body length in (0, 80], got %d (%q)", gotLen, srcCapped.SessionTitle)
	}

	// 5. Empty lastUserInput on Stop falls back to Machine.SessionTitleHint(convID).
	h.machine.UpsertSessionWithAgent("hint-conv-1", "agy", "Antigravity", "", "/Users/dev/agy-pet", "edit_file", "修复顶部任务角标显示逻辑", "working")
	srcHint := h.srv.resolveTaskReportSource("hint-conv-1", "", "Antigravity", "")
	if srcHint.SessionTitle != "修复顶部任务角标显示逻辑" {
		t.Fatalf("expected SessionTitleHint fallback, got %q", srcHint.SessionTitle)
	}

	// Also verify fallback after CompleteSession moves the task to completedTasks.
	h.machine.CompleteSessionWithAgent("hint-conv-1", "agy", "Antigravity", "/Users/dev/agy-pet", "", "done")
	srcHintDone := h.srv.resolveTaskReportSource("hint-conv-1", "", "Antigravity", "")
	if srcHintDone.SessionTitle != "修复顶部任务角标显示逻辑" {
		t.Fatalf("expected completed SessionTitleHint fallback, got %q", srcHintDone.SessionTitle)
	}
}
