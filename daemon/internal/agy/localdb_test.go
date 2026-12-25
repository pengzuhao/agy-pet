package agy

import (
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func appendProtoVarint(dst []byte, fieldNum uint64, val uint64) []byte {
	dst = binary.AppendUvarint(dst, (fieldNum<<3)|0)
	return binary.AppendUvarint(dst, val)
}

func appendProtoBytes(dst []byte, fieldNum uint64, payload []byte) []byte {
	dst = binary.AppendUvarint(dst, (fieldNum<<3)|2)
	dst = binary.AppendUvarint(dst, uint64(len(payload)))
	return append(dst, payload...)
}

func appendProtoFixed64(dst []byte, fieldNum uint64, val uint64) []byte {
	dst = binary.AppendUvarint(dst, (fieldNum<<3)|1)
	return binary.LittleEndian.AppendUint64(dst, val)
}

func appendProtoFixed32(dst []byte, fieldNum uint64, val uint32) []byte {
	dst = binary.AppendUvarint(dst, (fieldNum<<3)|5)
	return binary.LittleEndian.AppendUint32(dst, val)
}

func TestHasRawSummaryApprovalField(t *testing.T) {
	// Nested message containing field 8 inside field 2 (must NOT trigger top-level field 8).
	innerWithField8 := appendProtoBytes(nil, 8, []byte("nested-not-top-level"))
	outerOnlyNested := appendProtoVarint(nil, 1, 42)
	outerOnlyNested = appendProtoBytes(outerOnlyNested, 2, innerWithField8)
	outerOnlyNested = appendProtoFixed64(outerOnlyNested, 3, 99)
	outerOnlyNested = appendProtoFixed32(outerOnlyNested, 5, 7)

	// Valid top-level message with field 8 non-empty bytes after several other wire types.
	validWithField8 := append([]byte(nil), outerOnlyNested...)
	validWithField8 = appendProtoBytes(validWithField8, 8, []byte{0x08, 0x01})
	validWithField8 = appendProtoVarint(validWithField8, 9, 1)

	// Top-level field 8 with empty bytes (len 0) -> false.
	emptyField8 := appendProtoBytes(appendProtoVarint(nil, 1, 1), 8, nil)

	// Top-level field 8 with wrong wire type (varint instead of length-delimited) -> false.
	varintField8 := appendProtoVarint(appendProtoVarint(nil, 1, 1), 8, 123)

	// Proto2 group containing field 8 -> false; followed by top-level field 8 -> true.
	groupWithField8 := binary.AppendUvarint(nil, (4<<3)|3) // start group 4
	groupWithField8 = appendProtoBytes(groupWithField8, 8, []byte("inside-group"))
	groupWithField8 = binary.AppendUvarint(groupWithField8, (4<<3)|4) // end group 4
	groupThenTop8 := appendProtoBytes(append([]byte(nil), groupWithField8...), 8, []byte("top-8"))

	// Truncated message claiming huge length for field 8 -> false.
	truncatedField8 := []byte{(8 << 3) | 2, 0x20, 0x01, 0x02}

	// Random ASCII starting with 'B' (0x42 == field 8, wire type 2) followed by invalid trailing bytes -> false.
	randomGarbage := []byte("B\x02ok\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff")

	cases := []struct {
		name string
		buf  []byte
		want bool
	}{
		{"nil", nil, false},
		{"empty", []byte{}, false},
		{"no_field_8_only_nested", outerOnlyNested, false},
		{"top_level_field_8_present", validWithField8, true},
		{"top_level_field_8_empty_bytes", emptyField8, false},
		{"top_level_field_8_varint_not_len", varintField8, false},
		{"field_8_inside_group_only", groupWithField8, false},
		{"group_then_top_level_field_8", groupThenTop8, true},
		{"truncated_field_8", truncatedField8, false},
		{"invalid_field_zero", []byte{0x02, 0x01, 0xaa}, false},
		{"random_garbage_starting_with_0x42", randomGarbage, false},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := hasRawSummaryApprovalField(tc.buf); got != tc.want {
				t.Fatalf("hasRawSummaryApprovalField(%x) = %v, want %v", tc.buf, got, tc.want)
			}
		})
	}
}

func TestIsValidConvID(t *testing.T) {
	valid := []string{
		"038a5316-f625-4eed-856a-c4f91f0daae7",
		"conv_123",
		"A1-b2_C3",
	}
	for _, id := range valid {
		if !isValidConvID(id) {
			t.Errorf("expected isValidConvID(%q) == true", id)
		}
	}
	invalid := []string{
		"",
		"../secret",
		"a/b",
		`a\b`,
		"abc' OR '1'='1",
		"abc; DROP TABLE conversation_summaries;",
		"conv with space",
		"conv\x00id",
		strings.Repeat("a", 129),
	}
	for _, id := range invalid {
		if isValidConvID(id) {
			t.Errorf("expected isValidConvID(%q) == false", id)
		}
	}
}

func runSQLiteSetup(t *testing.T, dbPath string, sql string) {
	t.Helper()
	if _, err := exec.LookPath("sqlite3"); err != nil {
		t.Skip("sqlite3 binary not available")
	}
	cmd := exec.Command("sqlite3", dbPath, sql)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("sqlite3 setup failed on %s: %v\n%s", dbPath, err, string(out))
	}
}

func createTestConvStepDB(t *testing.T, appDataDir, convID string, statuses ...int) string {
	t.Helper()
	convsDir := filepath.Join(appDataDir, "conversations")
	if err := os.MkdirAll(convsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	dbPath := filepath.Join(convsDir, convID+".db")
	var sb strings.Builder
	sb.WriteString("PRAGMA journal_mode=WAL;\n")
	sb.WriteString("CREATE TABLE IF NOT EXISTS steps (idx INTEGER PRIMARY KEY, step_type TEXT, status INTEGER);\n")
	sb.WriteString("DELETE FROM steps;\n")
	for i, st := range statuses {
		fmt.Fprintf(&sb, "INSERT INTO steps(idx, step_type, status) VALUES (%d, 'STEP', %d);\n", i+1, st)
	}
	runSQLiteSetup(t, dbPath, sb.String())
	return dbPath
}

func TestInspectLocalConversationsEndToEnd(t *testing.T) {
	appDir := t.TempDir()
	summariesDB := filepath.Join(appDir, "conversation_summaries.db")

	rawApprovalBlob := appendProtoBytes(appendProtoVarint(nil, 1, 1), 8, []byte{0x08, 0x01, 0x10, 0x02})
	rawRunningBlob := appendProtoBytes(appendProtoVarint(nil, 1, 2), 2, []byte("running-no-field-8"))

	nowUTC := time.Now().UTC()
	recentSQLiteTS := nowUTC.Add(-5 * time.Minute).Format("2006-01-02 15:04:05")
	recentRFC3339TS := nowUTC.Add(-2 * time.Minute).Format(time.RFC3339Nano)
	oldSQLiteTS := nowUTC.Add(-24 * time.Hour).Format("2006-01-02 15:04:05")

	setupSQL := fmt.Sprintf(`
PRAGMA journal_mode=WAL;
CREATE TABLE conversation_summaries (
	conversation_id TEXT PRIMARY KEY,
	title TEXT,
	status TEXT,
	last_modified_time TEXT,
	parent_conversation_id TEXT,
	raw_summary BLOB
);
CREATE TABLE conversation_parents (
	conversation_id TEXT PRIMARY KEY,
	parent_id TEXT
);

-- 1) Running conversation blocked on approval via raw_summary field 8 (with multiline/pipe/unicode title)
INSERT INTO conversation_summaries VALUES (
	'conv-field8',
	'审批测试 | line1' || char(10) || 'line2',
	'CASCADE_RUN_STATUS_RUNNING',
	'%s',
	'',
	X'%s'
);

-- 2) Running conversation without field 8, but conversations/<id>.db latest step status == 9
INSERT INTO conversation_summaries VALUES (
	'conv-step9',
	'Step 9 Approval',
	'CASCADE_RUN_STATUS_RUNNING',
	'%s',
	'',
	X'%s'
);

-- 3) Actively running conversation (step status == 2)
INSERT INTO conversation_summaries VALUES (
	'conv-step2',
	'Active Running',
	'CASCADE_RUN_STATUS_RUNNING',
	'%s',
	'',
	X'%s'
);

-- 4) Generating conversation (step status == 8)
INSERT INTO conversation_summaries VALUES (
	'conv-step8',
	'Generating Response',
	'CASCADE_RUN_STATUS_RUNNING',
	'%s',
	'',
	X'%s'
);

-- 5) Done conversation (IDLE, step status == 3)
INSERT INTO conversation_summaries VALUES (
	'conv-idle',
	'Completed Task',
	'CASCADE_RUN_STATUS_IDLE',
	'%s',
	'',
	X'%s'
);

-- 6) Subagent whose parent comes from conversation_parents table (parent_conversation_id empty)
INSERT INTO conversation_summaries VALUES (
	'conv-child-via-parents',
	'Worker Subagent',
	'CASCADE_RUN_STATUS_RUNNING',
	'%s',
	'',
	X'%s'
);
INSERT INTO conversation_parents VALUES ('conv-child-via-parents', 'conv-step2');

-- 7) Subagent whose parent comes directly from parent_conversation_id column
INSERT INTO conversation_summaries VALUES (
	'conv-child-direct',
	'Direct Child',
	'CASCADE_RUN_STATUS_IDLE',
	'%s',
	'conv-step2',
	X''
);

-- 8) Old IDLE conversation (>2h ago): excluded from bulk query, reachable via InspectLocalConversationFromDir
INSERT INTO conversation_summaries VALUES (
	'conv-old-idle',
	'Old Archive',
	'CASCADE_RUN_STATUS_IDLE',
	'%s',
	'',
	X''
);
`,
		recentSQLiteTS, hex.EncodeToString(rawApprovalBlob),
		recentRFC3339TS, hex.EncodeToString(rawRunningBlob),
		recentSQLiteTS, hex.EncodeToString(rawRunningBlob),
		recentSQLiteTS, hex.EncodeToString(rawRunningBlob),
		recentSQLiteTS, hex.EncodeToString(rawRunningBlob),
		recentSQLiteTS, hex.EncodeToString(rawRunningBlob),
		recentSQLiteTS,
		oldSQLiteTS,
	)
	runSQLiteSetup(t, summariesDB, setupSQL)

	createTestConvStepDB(t, appDir, "conv-step9", 2, 3, 9)
	createTestConvStepDB(t, appDir, "conv-step2", 3, 2)
	createTestConvStepDB(t, appDir, "conv-step8", 2, 8)
	createTestConvStepDB(t, appDir, "conv-idle", 2, 3)

	convs, ok := InspectLocalConversationsFromDir(appDir)
	if !ok {
		t.Fatal("expected InspectLocalConversationsFromDir to succeed")
	}

	// Verify field 8 approval & special character title decoding.
	cField8, exists := convs["conv-field8"]
	if !exists || !cField8.WaitingForApproval {
		t.Fatalf("expected conv-field8 WaitingForApproval=true, got %+v (exists=%v)", cField8, exists)
	}
	if cField8.Title != "审批测试 | line1\nline2" {
		t.Fatalf("unexpected decoded title: %q", cField8.Title)
	}
	if cField8.LastModified.IsZero() {
		t.Fatal("expected non-zero LastModified for conv-field8")
	}

	// Verify step status == 9 approval fallback.
	cStep9, exists := convs["conv-step9"]
	if !exists || !cStep9.WaitingForApproval {
		t.Fatalf("expected conv-step9 WaitingForApproval=true, got %+v (exists=%v)", cStep9, exists)
	}
	if cStep9.LastModified.IsZero() {
		t.Fatal("expected non-zero RFC3339 LastModified for conv-step9")
	}

	// Verify step status == 2 / 8 / 3 do NOT report WaitingForApproval.
	for _, id := range []string{"conv-step2", "conv-step8", "conv-idle"} {
		c, exists := convs[id]
		if !exists {
			t.Fatalf("expected %s in results", id)
		}
		if c.WaitingForApproval {
			t.Fatalf("expected %s WaitingForApproval=false, got %+v", id, c)
		}
	}

	// Verify parent/subagent detection from both conversation_parents and parent_conversation_id.
	if got := convs["conv-child-via-parents"].ParentConversationID; got != "conv-step2" {
		t.Fatalf("expected ParentConversationID=conv-step2 via conversation_parents, got %q", got)
	}
	if got := convs["conv-child-direct"].ParentConversationID; got != "conv-step2" {
		t.Fatalf("expected ParentConversationID=conv-step2 via parent_conversation_id, got %q", got)
	}

	// Old IDLE row should be excluded from bulk recent query...
	if _, inBulk := convs["conv-old-idle"]; inBulk {
		t.Fatal("expected >2h old IDLE conversation to be excluded from bulk query")
	}
	// ...but InspectLocalConversationFromDir should still locate it on demand.
	oldConv, foundOld := InspectLocalConversationFromDir(appDir, "conv-old-idle")
	if !foundOld || oldConv.Title != "Old Archive" {
		t.Fatalf("expected InspectLocalConversationFromDir to find old row, got %+v found=%v", oldConv, foundOld)
	}

	// Cache hit check: repeating InspectLocalConversationsFromDir & InspectLocalConversationFromDir
	// without modifying any DB file must spawn ZERO sqlite3 subprocesses.
	beforeCount := localDBExecCounter.Load()
	convs2, ok2 := InspectLocalConversationsFromDir(appDir)
	if !ok2 || len(convs2) != len(convs) {
		t.Fatalf("cached InspectLocalConversationsFromDir failed: ok=%v len=%d", ok2, len(convs2))
	}
	if _, okOld2 := InspectLocalConversationFromDir(appDir, "conv-old-idle"); !okOld2 {
		t.Fatal("cached InspectLocalConversationFromDir failed for conv-old-idle")
	}
	if afterCount := localDBExecCounter.Load(); afterCount != beforeCount {
		t.Fatalf("expected 0 sqlite3 subprocesses on cache hit, got %d", afterCount-beforeCount)
	}

	// Mutating returned map must not pollute internal cache.
	delete(convs2, "conv-field8")
	convs3, _ := InspectLocalConversationsFromDir(appDir)
	if _, stillThere := convs3["conv-field8"]; !stillThere {
		t.Fatal("mutating returned map corrupted internal cache")
	}

	// Updating conversations/conv-step2.db to latest step status == 9 (without touching
	// conversation_summaries.db) must invalidate ONLY conv-step2's step cache and report WaitingForApproval=true.
	time.Sleep(15 * time.Millisecond)
	createTestConvStepDB(t, appDir, "conv-step2", 3, 2, 9)
	convs4, ok4 := InspectLocalConversationsFromDir(appDir)
	if !ok4 || !convs4["conv-step2"].WaitingForApproval {
		t.Fatalf("expected conv-step2 to flip WaitingForApproval=true after step DB update, got %+v", convs4["conv-step2"])
	}

	// Invalid / injection convID must be rejected immediately with 0 subprocesses.
	beforeBad := localDBExecCounter.Load()
	if _, badOK := InspectLocalConversationFromDir(appDir, "../etc/passwd"); badOK {
		t.Fatal("expected traversal convID to be rejected")
	}
	if _, badOK := InspectLocalConversationFromDir(appDir, "x' OR 1=1--"); badOK {
		t.Fatal("expected SQL injection convID to be rejected")
	}
	if localDBExecCounter.Load() != beforeBad {
		t.Fatal("expected 0 subprocesses for invalid convID")
	}
}

func TestInspectLocalConversationsWALCacheInvalidation(t *testing.T) {
	appDir := t.TempDir()
	summariesDB := filepath.Join(appDir, "conversation_summaries.db")
	nowTS := time.Now().UTC().Format("2006-01-02 15:04:05")

	runSQLiteSetup(t, summariesDB, fmt.Sprintf(`
CREATE TABLE conversation_summaries (
	conversation_id TEXT PRIMARY KEY,
	title TEXT,
	status TEXT,
	last_modified_time TEXT,
	parent_conversation_id TEXT,
	raw_summary BLOB
);
INSERT INTO conversation_summaries VALUES ('c-wal', 'Initial', 'CASCADE_RUN_STATUS_RUNNING', '%s', '', X'');
`, nowTS))

	// First call populates cache (also verifies graceful fallback when conversation_parents table is absent).
	convs, ok := InspectLocalConversationsFromDir(appDir)
	if !ok || convs["c-wal"].Title != "Initial" {
		t.Fatalf("expected initial read to succeed without conversation_parents table, got ok=%v convs=%+v", ok, convs)
	}

	// Creating/modifying a -wal file changes the combined (.db + .db-wal) fingerprint and forces cache refresh.
	before := localDBExecCounter.Load()
	walPath := summariesDB + "-wal"
	if err := os.WriteFile(walPath, []byte("simulated-wal-touch"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Remove invalid dummy wal after verifying fingerprint differs, or test real DB write + touch.
	fpWithWal := statDBFingerprint(summariesDB)
	_ = os.Remove(walPath)
	fpWithoutWal := statDBFingerprint(summariesDB)
	if fpWithWal == fpWithoutWal {
		t.Fatal("expected dbFingerprint to detect -wal presence/size changes")
	}

	// Real update to summariesDB must invalidate cache and return updated title.
	time.Sleep(15 * time.Millisecond)
	runSQLiteSetup(t, summariesDB, "UPDATE conversation_summaries SET title = 'Updated Title' WHERE conversation_id = 'c-wal';")
	convs2, ok2 := InspectLocalConversationsFromDir(appDir)
	if !ok2 || convs2["c-wal"].Title != "Updated Title" {
		t.Fatalf("expected cache invalidation on DB update, got ok=%v conv=%+v", ok2, convs2["c-wal"])
	}
	if localDBExecCounter.Load() <= before {
		t.Fatal("expected sqlite3 to re-run after DB update")
	}

	// Verify live WAL writer: while an external sqlite3 session holds the DB open in WAL mode
	// and writes new frames only to -wal (not checkpointing main .db), our reader reads them
	// strictly read-only AND detects -wal changes to invalidate cache.
	if _, err := exec.LookPath("sqlite3"); err != nil {
		return
	}
	cmd := exec.Command("sqlite3", summariesDB)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = stdin.Close()
		_ = cmd.Wait()
	}()

	waitMarker := func(sqlCmd, marker string) {
		t.Helper()
		_, err := fmt.Fprintf(stdin, "%s\nSELECT '%s';\n", sqlCmd, marker)
		if err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, 256)
		var acc string
		for !strings.Contains(acc, marker) {
			n, rerr := stdout.Read(buf)
			if n > 0 {
				acc += string(buf[:n])
			}
			if rerr != nil {
				t.Fatalf("failed reading marker %s: %v (acc=%q)", marker, rerr, acc)
			}
		}
	}

	waitMarker("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; UPDATE conversation_summaries SET title = 'WAL Frame 1' WHERE conversation_id = 'c-wal';", "READY1")
	convsWal1, okW1 := InspectLocalConversationsFromDir(appDir)
	if !okW1 || convsWal1["c-wal"].Title != "WAL Frame 1" {
		t.Fatalf("expected live WAL Frame 1, got ok=%v conv=%+v", okW1, convsWal1["c-wal"])
	}
	time.Sleep(15 * time.Millisecond)
	waitMarker("UPDATE conversation_summaries SET title = 'WAL Frame 2' WHERE conversation_id = 'c-wal';", "READY2")
	convsWal2, okW2 := InspectLocalConversationsFromDir(appDir)
	if !okW2 || convsWal2["c-wal"].Title != "WAL Frame 2" {
		t.Fatalf("expected cache invalidation from -wal growth to WAL Frame 2, got ok=%v conv=%+v", okW2, convsWal2["c-wal"])
	}
}

func TestInspectLocalConversationsFallbacks(t *testing.T) {
	// 1) Missing DB directory -> (nil, false) with 0 subprocesses.
	emptyDir := t.TempDir()
	before := localDBExecCounter.Load()
	if convs, ok := InspectLocalConversationsFromDir(emptyDir); ok || convs != nil {
		t.Fatalf("expected (nil, false) for missing DB, got (%+v, %v)", convs, ok)
	}
	if localDBExecCounter.Load() != before {
		t.Fatal("expected 0 subprocesses when DB file does not exist")
	}

	// 2) Missing sqlite3 binary in PATH -> (nil, false) gracefully.
	fakeDB := filepath.Join(emptyDir, "conversation_summaries.db")
	if err := os.WriteFile(fakeDB, []byte("not-empty"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", "")
	if convs, ok := InspectLocalConversationsFromDir(emptyDir); ok || convs != nil {
		t.Fatalf("expected (nil, false) when sqlite3 is unavailable, got (%+v, %v)", convs, ok)
	}
}

func TestInspectLocalConversationsConcurrentRaceSafe(t *testing.T) {
	appDir := t.TempDir()
	summariesDB := filepath.Join(appDir, "conversation_summaries.db")
	nowTS := time.Now().UTC().Format("2006-01-02 15:04:05")
	runSQLiteSetup(t, summariesDB, fmt.Sprintf(`
CREATE TABLE conversation_summaries (
	conversation_id TEXT PRIMARY KEY,
	title TEXT,
	status TEXT,
	last_modified_time TEXT,
	parent_conversation_id TEXT,
	raw_summary BLOB
);
CREATE TABLE conversation_parents (
	conversation_id TEXT PRIMARY KEY,
	parent_id TEXT
);
INSERT INTO conversation_summaries VALUES ('c-race', 'Race Check', 'CASCADE_RUN_STATUS_RUNNING', '%s', '', X'');
`, nowTS))
	createTestConvStepDB(t, appDir, "c-race", 2)

	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				m, ok := InspectLocalConversationsFromDir(appDir)
				if !ok || m["c-race"].ID != "c-race" {
					t.Errorf("unexpected concurrent result: ok=%v m=%+v", ok, m)
					return
				}
				m["c-race"] = LocalConvState{ID: "mutated"}
				if st, ok2 := InspectLocalConversationFromDir(appDir, "c-race"); !ok2 || st.ID != "c-race" {
					t.Errorf("unexpected single concurrent result: ok=%v st=%+v", ok2, st)
					return
				}
			}
		}()
	}
	wg.Wait()
}
