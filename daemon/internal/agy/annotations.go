package agy

import (
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// AnnotationState holds read/archive metadata parsed from Antigravity's
// ~/.gemini/antigravity/annotations/<conversation_id>.pbtxt file.
type AnnotationState struct {
	Exists           bool
	Archived         bool
	LastUserViewTime time.Time
}

const (
	annotationMaxBytes        = 256 * 1024
	annotationMaxCacheEntries = 512
)

type annotationCacheEntry struct {
	fp    fileFingerprint
	state AnnotationState
}

var (
	annotationCacheMu sync.Mutex
	annotationCache   = make(map[string]annotationCacheEntry)
)

// InspectConversationAnnotation reads read/archive state for convID from
// Antigravity's default ~/.gemini/antigravity/annotations/<convID>.pbtxt.
func InspectConversationAnnotation(convID string) AnnotationState {
	dir := defaultAntigravityDataDir()
	if dir == "" {
		return AnnotationState{}
	}
	return InspectConversationAnnotationFromDir(dir, convID)
}

// InspectConversationAnnotationFromDir reads annotations/<convID>.pbtxt under dataDir.
// Results are cached by (mtime, size) so repeated reconcile ticks only incur a cheap stat.
func InspectConversationAnnotationFromDir(dataDir, convID string) AnnotationState {
	convID = strings.TrimSpace(convID)
	if !isSafeAnnotationConvID(convID) || strings.TrimSpace(dataDir) == "" {
		return AnnotationState{}
	}

	annDir := filepath.Clean(filepath.Join(dataDir, "annotations"))
	target := filepath.Join(annDir, convID+".pbtxt")
	rel, err := filepath.Rel(annDir, target)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return AnnotationState{}
	}

	info, err := os.Lstat(target)
	if err != nil {
		if os.IsNotExist(err) {
			annotationCacheMu.Lock()
			delete(annotationCache, target)
			annotationCacheMu.Unlock()
		}
		return AnnotationState{}
	}
	// Reject symlinks, directories, FIFOs, and abnormally large files.
	if !info.Mode().IsRegular() || info.Size() > annotationMaxBytes {
		return AnnotationState{}
	}

	fp := fileFingerprint{
		exists:  true,
		modTime: info.ModTime(),
		size:    info.Size(),
	}

	annotationCacheMu.Lock()
	if cached, ok := annotationCache[target]; ok && cached.fp.equal(fp) {
		annotationCacheMu.Unlock()
		return cached.state
	}
	annotationCacheMu.Unlock()

	f, err := os.Open(target)
	if err != nil {
		return AnnotationState{}
	}
	rawBytes, readErr := io.ReadAll(io.LimitReader(f, annotationMaxBytes+1))
	_ = f.Close()
	if readErr != nil || len(rawBytes) > annotationMaxBytes {
		return AnnotationState{}
	}

	archived, lastView := parseAnnotationTextProto(string(rawBytes))
	st := AnnotationState{
		Exists:           true,
		Archived:         archived,
		LastUserViewTime: lastView,
	}

	annotationCacheMu.Lock()
	if len(annotationCache) >= annotationMaxCacheEntries {
		annotationCache = make(map[string]annotationCacheEntry)
	}
	annotationCache[target] = annotationCacheEntry{fp: fp, state: st}
	annotationCacheMu.Unlock()
	return st
}

func isSafeAnnotationConvID(convID string) bool {
	if convID == "" || len(convID) > 128 {
		return false
	}
	if strings.Contains(convID, "..") {
		return false
	}
	for i := 0; i < len(convID); i++ {
		c := convID[i]
		ok := (c >= 'a' && c <= 'z') ||
			(c >= 'A' && c <= 'Z') ||
			(c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.'
		if !ok {
			return false
		}
	}
	return true
}

// parseAnnotationTextProto parses top-level `archived` and `last_user_view_time`
// fields from protobuf text format without being fooled by quoted string values.
func parseAnnotationTextProto(src string) (archived bool, lastView time.Time) {
	i := 0
	n := len(src)

	for i < n {
		i = skipTextProtoWSAndComments(src, i)
		if i >= n {
			break
		}

		// Read top-level field name.
		start := i
		for i < n && isIdentChar(src[i]) {
			i++
		}
		if i == start {
			// Skip unexpected punctuation/delimiters safely so scanning always progresses.
			i++
			continue
		}
		field := src[start:i]
		i = skipTextProtoWSAndComments(src, i)

		// Optional ':' between field name and value/message.
		hasColon := false
		if i < n && src[i] == ':' {
			hasColon = true
			i++
			i = skipTextProtoWSAndComments(src, i)
		}
		if i >= n {
			break
		}

		switch src[i] {
		case '{', '<':
			closeCh := byte('}')
			if src[i] == '<' {
				closeCh = '>'
			}
			bodyStart := i + 1
			end := skipTextProtoBlock(src, i, closeCh)
			if field == "last_user_view_time" && end > bodyStart {
				if ts, ok := parseProtoTimestampBlock(src[bodyStart : end-1]); ok {
					lastView = ts
				}
			}
			i = end
		case '[':
			i = skipTextProtoList(src, i)
		case '"', '\'':
			// Quoted string (protobuf text format allows adjacent concatenated literals).
			for i < n && (src[i] == '"' || src[i] == '\'') {
				i = skipTextProtoQuoted(src, i)
				i = skipTextProtoWSAndComments(src, i)
			}
		default:
			if !hasColon {
				// Malformed/unknown token; advance one byte to avoid infinite loop.
				i++
				continue
			}
			valStart := i
			for i < n && !isScalarStop(src[i]) {
				i++
			}
			val := strings.TrimSpace(src[valStart:i])
			if field == "archived" {
				if strings.EqualFold(val, "true") || val == "1" {
					archived = true
				} else if strings.EqualFold(val, "false") || val == "0" {
					archived = false
				}
			}
		}
	}

	return archived, lastView
}

func parseProtoTimestampBlock(body string) (time.Time, bool) {
	var (
		hasSec bool
		sec    int64
		nanos  int64
	)
	i := 0
	n := len(body)
	for i < n {
		i = skipTextProtoWSAndComments(body, i)
		if i >= n {
			break
		}
		start := i
		for i < n && isIdentChar(body[i]) {
			i++
		}
		if i == start {
			i++
			continue
		}
		key := body[start:i]
		i = skipTextProtoWSAndComments(body, i)
		if i < n && body[i] == ':' {
			i++
			i = skipTextProtoWSAndComments(body, i)
		}
		valStart := i
		for i < n && !isScalarStop(body[i]) {
			i++
		}
		val := strings.TrimSpace(body[valStart:i])
		switch key {
		case "seconds":
			if v, err := strconv.ParseInt(val, 10, 64); err == nil && v > 0 {
				sec = v
				hasSec = true
			}
		case "nanos":
			if v, err := strconv.ParseInt(val, 10, 64); err == nil && v >= 0 && v < 1_000_000_000 {
				nanos = v
			}
		}
	}
	if !hasSec {
		return time.Time{}, false
	}
	return time.Unix(sec, nanos), true
}

func skipTextProtoWSAndComments(src string, i int) int {
	n := len(src)
	for i < n {
		c := src[i]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == ';' {
			i++
			continue
		}
		if c == '#' {
			for i < n && src[i] != '\n' {
				i++
			}
			continue
		}
		break
	}
	return i
}

func skipTextProtoQuoted(src string, i int) int {
	n := len(src)
	if i >= n {
		return n
	}
	quote := src[i]
	i++
	for i < n {
		if src[i] == '\\' {
			i += 2
			continue
		}
		if src[i] == quote {
			return i + 1
		}
		i++
	}
	return n
}

func skipTextProtoBlock(src string, i int, closeCh byte) int {
	n := len(src)
	openCh := src[i]
	depth := 0
	for i < n {
		switch src[i] {
		case '"', '\'':
			i = skipTextProtoQuoted(src, i)
		case '#':
			for i < n && src[i] != '\n' {
				i++
			}
		case openCh:
			depth++
			i++
		case closeCh:
			depth--
			i++
			if depth == 0 {
				return i
			}
		default:
			i++
		}
	}
	return n
}

func skipTextProtoList(src string, i int) int {
	n := len(src)
	depth := 0
	for i < n {
		switch src[i] {
		case '"', '\'':
			i = skipTextProtoQuoted(src, i)
		case '#':
			for i < n && src[i] != '\n' {
				i++
			}
		case '[':
			depth++
			i++
		case ']':
			depth--
			i++
			if depth == 0 {
				return i
			}
		default:
			i++
		}
	}
	return n
}

func isIdentChar(c byte) bool {
	return (c >= 'a' && c <= 'z') ||
		(c >= 'A' && c <= 'Z') ||
		(c >= '0' && c <= '9') ||
		c == '_'
}

func isScalarStop(c byte) bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
		c == ',' || c == ';' || c == '}' || c == '>' || c == ']' || c == '#'
}
