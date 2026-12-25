package agy

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// LocalConvState represents a conversation's ground-truth state read from Antigravity's
// local SQLite databases (~/.gemini/antigravity/conversation_summaries.db and
// ~/.gemini/antigravity/conversations/<id>.db).
type LocalConvState struct {
	ID                   string
	Title                string
	Status               string // e.g. "CASCADE_RUN_STATUS_RUNNING", "CASCADE_RUN_STATUS_IDLE"
	ParentConversationID string // non-empty if subagent / child conversation
	WaitingForApproval   bool   // true when raw_summary has field 8 or latest step status == 9
	LastModified         time.Time
}

const (
	localDBQueryTimeout    = 1500 * time.Millisecond
	localDBFieldSeparator  = "\x1f"
	localDBRunningStatus   = "CASCADE_RUN_STATUS_RUNNING"
	localDBApprovalStepVal = 9
	localDBMaxCacheEntries = 512
)

type fileFingerprint struct {
	exists  bool
	modTime time.Time
	size    int64
}

type dbFingerprint struct {
	main fileFingerprint
	wal  fileFingerprint
}

func (a fileFingerprint) equal(b fileFingerprint) bool {
	return a.exists == b.exists && a.size == b.size && a.modTime.Equal(b.modTime)
}

func (a dbFingerprint) equal(b dbFingerprint) bool {
	return a.main.equal(b.main) && a.wal.equal(b.wal)
}

type summariesCacheEntry struct {
	fp      dbFingerprint
	convs   map[string]LocalConvState
	singles map[string]singleLookupResult
}

type singleLookupResult struct {
	found bool
	state LocalConvState
}

type stepApprovalCacheEntry struct {
	fp      dbFingerprint
	waiting bool
}

var (
	localDBMu           sync.Mutex
	summariesCache      = make(map[string]*summariesCacheEntry)
	stepApprovalCache   = make(map[string]stepApprovalCacheEntry)
	parentsTableMissing = make(map[string]bool)
	localDBExecCounter  atomic.Int64 // incremented per sqlite3 subprocess execution (for tests)
)

// InspectLocalConversations reads recent/active conversations from Antigravity's local
// conversation_summaries.db (read-only, cached by (.db + .db-wal) mtime/size).
// Also checks conversations/<id>.db latest step status == 9 when needed for RUNNING conversations.
// Returns (map[convID]LocalConvState, true) when available, or (nil, false) if DB or sqlite3 CLI is unavailable.
func InspectLocalConversations() (map[string]LocalConvState, bool) {
	dir := defaultAntigravityDataDir()
	if dir == "" {
		return nil, false
	}
	return InspectLocalConversationsFromDir(dir)
}

// InspectLocalConversation returns a single conversation's state from the local cache/DB.
func InspectLocalConversation(convID string) (LocalConvState, bool) {
	dir := defaultAntigravityDataDir()
	if dir == "" {
		return LocalConvState{}, false
	}
	return InspectLocalConversationFromDir(dir, convID)
}

func defaultAntigravityDataDir() string {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ""
	}
	return filepath.Join(home, ".gemini", "antigravity")
}

// InspectLocalConversationsFromDir reads recent/active conversations from the given
// Antigravity data directory (testable without depending on ~/.gemini/antigravity/).
func InspectLocalConversationsFromDir(appDataDir string) (map[string]LocalConvState, bool) {
	appDataDir = filepath.Clean(strings.TrimSpace(appDataDir))
	if appDataDir == "" || appDataDir == "." {
		return nil, false
	}
	summariesPath := filepath.Join(appDataDir, "conversation_summaries.db")
	fp := statDBFingerprint(summariesPath)
	if !fp.main.exists {
		return nil, false
	}

	baseConvs, ok := loadSummariesCached(appDataDir, summariesPath, fp)
	if !ok {
		return nil, false
	}

	out := make(map[string]LocalConvState, len(baseConvs))
	for id, st := range baseConvs {
		if st.Status == localDBRunningStatus && !st.WaitingForApproval {
			if inspectConvStepWaiting(appDataDir, id) {
				st.WaitingForApproval = true
			}
		}
		out[id] = st
	}
	return out, true
}

// InspectLocalConversationFromDir returns a single conversation's state from appDataDir.
func InspectLocalConversationFromDir(appDataDir, convID string) (LocalConvState, bool) {
	convID = strings.TrimSpace(convID)
	if !isValidConvID(convID) {
		return LocalConvState{}, false
	}
	appDataDir = filepath.Clean(strings.TrimSpace(appDataDir))
	if appDataDir == "" || appDataDir == "." {
		return LocalConvState{}, false
	}
	summariesPath := filepath.Join(appDataDir, "conversation_summaries.db")
	fp := statDBFingerprint(summariesPath)
	if !fp.main.exists {
		return LocalConvState{}, false
	}

	baseConvs, ok := loadSummariesCached(appDataDir, summariesPath, fp)
	if !ok {
		return LocalConvState{}, false
	}

	if st, exists := baseConvs[convID]; exists {
		if st.Status == localDBRunningStatus && !st.WaitingForApproval {
			if inspectConvStepWaiting(appDataDir, convID) {
				st.WaitingForApproval = true
			}
		}
		return st, true
	}

	// Fallback targeted lookup for an older conversation outside the recent window,
	// cached against the same summaries DB fingerprint.
	localDBMu.Lock()
	if entry, ok := summariesCache[appDataDir]; ok && entry.fp.equal(fp) {
		if res, cached := entry.singles[convID]; cached {
			localDBMu.Unlock()
			if !res.found {
				return LocalConvState{}, false
			}
			st := res.state
			if st.Status == localDBRunningStatus && !st.WaitingForApproval {
				if inspectConvStepWaiting(appDataDir, convID) {
					st.WaitingForApproval = true
				}
			}
			return st, true
		}
	}
	localDBMu.Unlock()

	st, found, queryOK := querySingleConversationSummary(summariesPath, fp, convID)
	if !queryOK {
		return LocalConvState{}, false
	}

	localDBMu.Lock()
	if entry, ok := summariesCache[appDataDir]; ok && entry.fp.equal(fp) {
		if entry.singles == nil {
			entry.singles = make(map[string]singleLookupResult)
		}
		if len(entry.singles) >= localDBMaxCacheEntries {
			entry.singles = make(map[string]singleLookupResult)
		}
		entry.singles[convID] = singleLookupResult{found: found, state: st}
	}
	localDBMu.Unlock()

	if !found {
		return LocalConvState{}, false
	}
	if st.Status == localDBRunningStatus && !st.WaitingForApproval {
		if inspectConvStepWaiting(appDataDir, convID) {
			st.WaitingForApproval = true
		}
	}
	return st, true
}

func loadSummariesCached(appDataDir, summariesPath string, fp dbFingerprint) (map[string]LocalConvState, bool) {
	localDBMu.Lock()
	if entry, ok := summariesCache[appDataDir]; ok && entry.fp.equal(fp) {
		convs := entry.convs
		localDBMu.Unlock()
		return convs, true
	}
	localDBMu.Unlock()

	convs, err := queryConversationSummaries(summariesPath, fp)
	if err != nil {
		return nil, false
	}

	localDBMu.Lock()
	if len(summariesCache) >= localDBMaxCacheEntries {
		summariesCache = make(map[string]*summariesCacheEntry)
	}
	summariesCache[appDataDir] = &summariesCacheEntry{
		fp:      fp,
		convs:   convs,
		singles: make(map[string]singleLookupResult),
	}
	localDBMu.Unlock()
	return convs, true
}

func inspectConvStepWaiting(appDataDir, convID string) bool {
	if !isValidConvID(convID) {
		return false
	}
	convDBPath := filepath.Join(appDataDir, "conversations", convID+".db")
	fp := statDBFingerprint(convDBPath)
	if !fp.main.exists {
		return false
	}

	localDBMu.Lock()
	if cached, ok := stepApprovalCache[convDBPath]; ok && cached.fp.equal(fp) {
		waiting := cached.waiting
		localDBMu.Unlock()
		return waiting
	}
	localDBMu.Unlock()

	waiting, err := queryConvStepWaiting(convDBPath, fp)
	if err != nil {
		return false
	}

	localDBMu.Lock()
	if len(stepApprovalCache) >= localDBMaxCacheEntries {
		stepApprovalCache = make(map[string]stepApprovalCacheEntry)
	}
	stepApprovalCache[convDBPath] = stepApprovalCacheEntry{
		fp:      fp,
		waiting: waiting,
	}
	localDBMu.Unlock()
	return waiting
}

func statDBFingerprint(dbPath string) dbFingerprint {
	return dbFingerprint{
		main: statRegularFile(dbPath),
		wal:  statRegularFile(dbPath + "-wal"),
	}
}

func statRegularFile(path string) fileFingerprint {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return fileFingerprint{}
	}
	return fileFingerprint{
		exists:  true,
		modTime: info.ModTime(),
		size:    info.Size(),
	}
}

// isValidConvID strictly accepts only alphanumeric, hyphen, and underscore IDs
// (standard UUIDs and safe test IDs), preventing path traversal and SQL/shell injection.
func isValidConvID(id string) bool {
	if len(id) == 0 || len(id) > 128 {
		return false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			continue
		}
		return false
	}
	return true
}

func sqliteReadOnlyURI(dbPath string, immutable bool) string {
	slashPath := filepath.ToSlash(dbPath)
	// Percent-encode characters that have special meaning in SQLite URI filenames.
	replacer := strings.NewReplacer("%", "%25", "?", "%3F", "#", "%23")
	encoded := replacer.Replace(slashPath)
	if immutable {
		return "file:" + encoded + "?mode=ro&immutable=1"
	}
	return "file:" + encoded + "?mode=ro"
}

func runSQLiteReadOnly(dbPath string, fp dbFingerprint, sqlQuery string) (string, error) {
	sqliteBin, err := exec.LookPath("sqlite3")
	if err != nil {
		return "", err
	}

	out, stderr, err := execSQLiteOnce(sqliteBin, sqliteReadOnlyURI(dbPath, false), sqlQuery)
	if err == nil {
		return out, nil
	}

	// SQLite WAL-mode databases cleanly closed by their writer leave no -shm/-wal files,
	// causing strict mode=ro opens to fail with SQLITE_CANTOPEN (14) because SQLite cannot
	// create -shm in read-only mode. When no non-empty -wal file exists, retry with immutable=1
	// (strictly read-only, touches nothing on disk).
	walMissingOrEmpty := !fp.wal.exists || fp.wal.size == 0
	if walMissingOrEmpty && isSQLiteCantOpenErr(stderr) {
		out2, stderr2, err2 := execSQLiteOnce(sqliteBin, sqliteReadOnlyURI(dbPath, true), sqlQuery)
		if err2 == nil {
			return out2, nil
		}
		return "", fmt.Errorf("sqlite3 query failed: %w (%s)", err2, strings.TrimSpace(stderr2))
	}

	return "", fmt.Errorf("sqlite3 query failed: %w (%s)", err, strings.TrimSpace(stderr))
}

func execSQLiteOnce(sqliteBin, uri, sqlQuery string) (string, string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), localDBQueryTimeout)
	defer cancel()

	localDBExecCounter.Add(1)
	cmd := exec.CommandContext(
		ctx,
		sqliteBin,
		"-readonly",
		"-batch",
		"-noheader",
		"-cmd", ".timeout 200",
		"-separator", localDBFieldSeparator,
		uri,
		sqlQuery,
	)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return stdout.String(), stderr.String(), err
}

func isSQLiteCantOpenErr(stderr string) bool {
	s := strings.ToLower(stderr)
	return strings.Contains(s, "unable to open database") || strings.Contains(s, "(14)")
}

const recentSummariesWithParentsSQL = `SELECT
	cs.conversation_id,
	hex(CAST(COALESCE(cs.title, '') AS BLOB)),
	COALESCE(cs.status, ''),
	COALESCE(cs.last_modified_time, ''),
	COALESCE(NULLIF(cs.parent_conversation_id, ''), cp.parent_id, ''),
	hex(COALESCE(cs.raw_summary, X''))
FROM conversation_summaries cs
LEFT JOIN conversation_parents cp ON cs.conversation_id = cp.conversation_id
WHERE (
    cs.status = 'CASCADE_RUN_STATUS_RUNNING'
    AND (
      COALESCE(cs.last_modified_time, '') = ''
      OR CASE
           WHEN typeof(cs.last_modified_time) IN ('integer', 'real') THEN
             datetime(
               CASE
                 WHEN cs.last_modified_time > 100000000000000000 THEN cs.last_modified_time / 1000000000
                 WHEN cs.last_modified_time > 100000000000000 THEN cs.last_modified_time / 1000000
                 WHEN cs.last_modified_time > 100000000000 THEN cs.last_modified_time / 1000
                 ELSE cs.last_modified_time
               END,
               'unixepoch'
             )
           ELSE
             datetime(cs.last_modified_time)
         END >= datetime('now', '-24 hours')
    )
  )
   OR CASE
        WHEN typeof(cs.last_modified_time) IN ('integer', 'real') THEN
          datetime(
            CASE
              WHEN cs.last_modified_time > 100000000000000000 THEN cs.last_modified_time / 1000000000
              WHEN cs.last_modified_time > 100000000000000 THEN cs.last_modified_time / 1000000
              WHEN cs.last_modified_time > 100000000000 THEN cs.last_modified_time / 1000
              ELSE cs.last_modified_time
            END,
            'unixepoch'
          )
        ELSE
          datetime(cs.last_modified_time)
      END >= datetime('now', '-2 hours')
ORDER BY cs.last_modified_time DESC
LIMIT 120;`

const recentSummariesNoParentsSQL = `SELECT
	cs.conversation_id,
	hex(CAST(COALESCE(cs.title, '') AS BLOB)),
	COALESCE(cs.status, ''),
	COALESCE(cs.last_modified_time, ''),
	COALESCE(cs.parent_conversation_id, ''),
	hex(COALESCE(cs.raw_summary, X''))
FROM conversation_summaries cs
WHERE (
    cs.status = 'CASCADE_RUN_STATUS_RUNNING'
    AND (
      COALESCE(cs.last_modified_time, '') = ''
      OR CASE
           WHEN typeof(cs.last_modified_time) IN ('integer', 'real') THEN
             datetime(
               CASE
                 WHEN cs.last_modified_time > 100000000000000000 THEN cs.last_modified_time / 1000000000
                 WHEN cs.last_modified_time > 100000000000000 THEN cs.last_modified_time / 1000000
                 WHEN cs.last_modified_time > 100000000000 THEN cs.last_modified_time / 1000
                 ELSE cs.last_modified_time
               END,
               'unixepoch'
             )
           ELSE
             datetime(cs.last_modified_time)
         END >= datetime('now', '-24 hours')
    )
  )
   OR CASE
        WHEN typeof(cs.last_modified_time) IN ('integer', 'real') THEN
          datetime(
            CASE
              WHEN cs.last_modified_time > 100000000000000000 THEN cs.last_modified_time / 1000000000
              WHEN cs.last_modified_time > 100000000000000 THEN cs.last_modified_time / 1000000
              WHEN cs.last_modified_time > 100000000000 THEN cs.last_modified_time / 1000
              ELSE cs.last_modified_time
            END,
            'unixepoch'
          )
        ELSE
          datetime(cs.last_modified_time)
      END >= datetime('now', '-2 hours')
ORDER BY cs.last_modified_time DESC
LIMIT 120;`

func isNoParentsTableErr(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "no such table") && strings.Contains(lower, "conversation_parents")
}

func isParentsTableMissing(summariesPath string) bool {
	localDBMu.Lock()
	missing := parentsTableMissing[summariesPath]
	localDBMu.Unlock()
	return missing
}

func markParentsTableMissing(summariesPath string) {
	localDBMu.Lock()
	if len(parentsTableMissing) >= localDBMaxCacheEntries {
		parentsTableMissing = make(map[string]bool)
	}
	parentsTableMissing[summariesPath] = true
	localDBMu.Unlock()
}

func queryConversationSummaries(summariesPath string, fp dbFingerprint) (map[string]LocalConvState, error) {
	if isParentsTableMissing(summariesPath) {
		raw, err := runSQLiteReadOnly(summariesPath, fp, recentSummariesNoParentsSQL)
		if err != nil {
			return nil, err
		}
		return parseSummaryRows(raw), nil
	}
	raw, err := runSQLiteReadOnly(summariesPath, fp, recentSummariesWithParentsSQL)
	if err != nil {
		if isNoParentsTableErr(err) {
			markParentsTableMissing(summariesPath)
			raw, err = runSQLiteReadOnly(summariesPath, fp, recentSummariesNoParentsSQL)
		}
		if err != nil {
			return nil, err
		}
	}
	return parseSummaryRows(raw), nil
}

func querySingleConversationSummary(summariesPath string, fp dbFingerprint, convID string) (LocalConvState, bool, bool) {
	if !isValidConvID(convID) {
		return LocalConvState{}, false, true
	}
	// convID is strictly validated to [a-zA-Z0-9_-] above; safe as a single-quoted SQL literal.
	fallbackQuery := fmt.Sprintf(`SELECT
	cs.conversation_id,
	hex(CAST(COALESCE(cs.title, '') AS BLOB)),
	COALESCE(cs.status, ''),
	COALESCE(cs.last_modified_time, ''),
	COALESCE(cs.parent_conversation_id, ''),
	hex(COALESCE(cs.raw_summary, X''))
FROM conversation_summaries cs
WHERE cs.conversation_id = '%s'
LIMIT 1;`, convID)

	parentsMissing := isParentsTableMissing(summariesPath)
	var (
		raw string
		err error
	)
	if parentsMissing {
		raw, err = runSQLiteReadOnly(summariesPath, fp, fallbackQuery)
	} else {
		query := fmt.Sprintf(`SELECT
	cs.conversation_id,
	hex(CAST(COALESCE(cs.title, '') AS BLOB)),
	COALESCE(cs.status, ''),
	COALESCE(cs.last_modified_time, ''),
	COALESCE(NULLIF(cs.parent_conversation_id, ''), cp.parent_id, ''),
	hex(COALESCE(cs.raw_summary, X''))
FROM conversation_summaries cs
LEFT JOIN conversation_parents cp ON cs.conversation_id = cp.conversation_id
WHERE cs.conversation_id = '%s'
LIMIT 1;`, convID)
		raw, err = runSQLiteReadOnly(summariesPath, fp, query)
		if err != nil && isNoParentsTableErr(err) {
			parentsMissing = true
			markParentsTableMissing(summariesPath)
			raw, err = runSQLiteReadOnly(summariesPath, fp, fallbackQuery)
		}
	}
	if err != nil {
		return LocalConvState{}, false, false
	}
	rows := parseSummaryRows(raw)
	if st, ok := rows[convID]; ok {
		return st, true, true
	}

	if parentsMissing {
		return LocalConvState{}, false, true
	}

	// If a brand-new subagent is registered in conversation_parents before its summary row flushes.
	parentQuery := fmt.Sprintf(`SELECT COALESCE(parent_id, '') FROM conversation_parents WHERE conversation_id = '%s' LIMIT 1;`, convID)
	parentRaw, err := runSQLiteReadOnly(summariesPath, fp, parentQuery)
	if err != nil {
		if isNoParentsTableErr(err) {
			markParentsTableMissing(summariesPath)
		}
		return LocalConvState{}, false, true
	}
	if parentID := strings.TrimSpace(parentRaw); parentID != "" {
		return LocalConvState{
			ID:                   convID,
			ParentConversationID: parentID,
		}, true, true
	}
	return LocalConvState{}, false, true
}

func queryConvStepWaiting(convDBPath string, fp dbFingerprint) (bool, error) {
	raw, err := runSQLiteReadOnly(convDBPath, fp, "SELECT status FROM steps ORDER BY idx DESC LIMIT 1;")
	if err != nil {
		return false, err
	}
	s := strings.TrimSpace(raw)
	if s == "" {
		return false, nil
	}
	statusCode, err := strconv.Atoi(s)
	if err != nil {
		return false, nil
	}
	return statusCode == localDBApprovalStepVal, nil
}

func parseSummaryRows(raw string) map[string]LocalConvState {
	out := make(map[string]LocalConvState)
	if strings.TrimSpace(raw) == "" {
		return out
	}
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimRight(line, "\r")
		if line == "" {
			continue
		}
		parts := strings.Split(line, localDBFieldSeparator)
		if len(parts) < 6 {
			continue
		}
		id := strings.TrimSpace(parts[0])
		if id == "" {
			continue
		}
		title := decodeHexString(parts[1])
		status := strings.TrimSpace(parts[2])
		lastMod := parseLocalDBTime(parts[3])
		parentID := strings.TrimSpace(parts[4])
		rawSummary, _ := hex.DecodeString(strings.TrimSpace(parts[5]))

		out[id] = LocalConvState{
			ID:                   id,
			Title:                strings.TrimSpace(title),
			Status:               status,
			ParentConversationID: parentID,
			WaitingForApproval:   hasRawSummaryApprovalField(rawSummary),
			LastModified:         lastMod,
		}
	}
	return out
}

func decodeHexString(hexStr string) string {
	hexStr = strings.TrimSpace(hexStr)
	if hexStr == "" {
		return ""
	}
	b, err := hex.DecodeString(hexStr)
	if err != nil {
		return ""
	}
	return string(b)
}

func parseLocalDBTime(raw string) time.Time {
	s := strings.TrimSpace(raw)
	if s == "" {
		return time.Time{}
	}
	layouts := []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02 15:04:05.999999999-07:00",
		"2006-01-02 15:04:05-07:00",
		"2006-01-02 15:04:05.999999999Z",
		"2006-01-02 15:04:05Z",
		"2006-01-02 15:04:05.999999999",
		"2006-01-02 15:04:05",
	}
	for _, layout := range layouts {
		if t, err := time.Parse(layout, s); err == nil {
			return t.UTC()
		}
	}
	// Support integer unix timestamps (seconds, milliseconds, microseconds, or nanoseconds).
	if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
		switch {
		case n > 100_000_000_000_000_000:
			return time.Unix(0, n).UTC()
		case n > 100_000_000_000_000:
			return time.UnixMicro(n).UTC()
		case n > 100_000_000_000:
			return time.UnixMilli(n).UTC()
		default:
			return time.Unix(n, 0).UTC()
		}
	}
	return time.Time{}
}

// hasRawSummaryApprovalField scans a protobuf-encoded raw_summary message at the top level
// and returns true iff the message is structurally valid wire format and contains a non-empty
// top-level field 8 (wire type 2, length-delimited), which Antigravity writes exclusively while
// a conversation is waiting on user approval.
func hasRawSummaryApprovalField(buf []byte) bool {
	if len(buf) == 0 {
		return false
	}
	found, err := scanProtoForTopLevelField8(buf, 0, 0)
	return err == nil && found
}

var errMalformedProto = errors.New("malformed protobuf wire data")

const maxProtoGroupDepth = 32

func scanProtoForTopLevelField8(buf []byte, endGroupField uint64, depth int) (bool, error) {
	if depth > maxProtoGroupDepth {
		return false, errMalformedProto
	}
	found := false
	pos := 0
	for pos < len(buf) {
		tag, n := binary.Uvarint(buf[pos:])
		if n <= 0 {
			return false, errMalformedProto
		}
		pos += n

		fieldNum := tag >> 3
		wireType := tag & 0x7
		if fieldNum == 0 {
			return false, errMalformedProto
		}

		switch wireType {
		case 0: // Varint
			_, vn := binary.Uvarint(buf[pos:])
			if vn <= 0 {
				return false, errMalformedProto
			}
			pos += vn
		case 1: // 64-bit
			if len(buf)-pos < 8 {
				return false, errMalformedProto
			}
			pos += 8
		case 2: // Length-delimited
			length, ln := binary.Uvarint(buf[pos:])
			if ln <= 0 {
				return false, errMalformedProto
			}
			pos += ln
			if length > uint64(len(buf)-pos) {
				return false, errMalformedProto
			}
			if depth == 0 && fieldNum == 8 && length > 0 {
				found = true
			}
			pos += int(length)
		case 3: // Start group (deprecated proto2)
			consumed, err := skipProtoGroup(buf[pos:], fieldNum, depth+1)
			if err != nil {
				return false, err
			}
			pos += consumed
		case 4: // End group
			if endGroupField == 0 || fieldNum != endGroupField {
				return false, errMalformedProto
			}
			return found, nil
		case 5: // 32-bit
			if len(buf)-pos < 4 {
				return false, errMalformedProto
			}
			pos += 4
		default:
			return false, errMalformedProto
		}
	}
	if endGroupField != 0 {
		return false, errMalformedProto
	}
	return found, nil
}

func skipProtoGroup(buf []byte, groupField uint64, depth int) (int, error) {
	if depth > maxProtoGroupDepth {
		return 0, errMalformedProto
	}
	pos := 0
	for pos < len(buf) {
		tag, n := binary.Uvarint(buf[pos:])
		if n <= 0 {
			return 0, errMalformedProto
		}
		pos += n

		fieldNum := tag >> 3
		wireType := tag & 0x7
		if fieldNum == 0 {
			return 0, errMalformedProto
		}
		switch wireType {
		case 0:
			_, vn := binary.Uvarint(buf[pos:])
			if vn <= 0 {
				return 0, errMalformedProto
			}
			pos += vn
		case 1:
			if len(buf)-pos < 8 {
				return 0, errMalformedProto
			}
			pos += 8
		case 2:
			length, ln := binary.Uvarint(buf[pos:])
			if ln <= 0 {
				return 0, errMalformedProto
			}
			pos += ln
			if length > uint64(len(buf)-pos) {
				return 0, errMalformedProto
			}
			pos += int(length)
		case 3:
			consumed, err := skipProtoGroup(buf[pos:], fieldNum, depth+1)
			if err != nil {
				return 0, err
			}
			pos += consumed
		case 4:
			if fieldNum != groupField {
				return 0, errMalformedProto
			}
			return pos, nil
		case 5:
			if len(buf)-pos < 4 {
				return 0, errMalformedProto
			}
			pos += 4
		default:
			return 0, errMalformedProto
		}
	}
	return 0, errMalformedProto
}
