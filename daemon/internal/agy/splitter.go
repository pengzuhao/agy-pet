package agy

import (
	"strings"
	"unicode/utf8"
)

// SentenceSplitter incrementally splits streaming Chinese/mixed text into natural
// spoken clauses.
//
// In natural mode (NewNaturalSentenceSplitter):
//   - First clause may cut early at a comma (，/,) once >= FirstClauseCommaMin (default 10) runes to minimize TTFA.
//   - Subsequent clauses cut at strong sentence boundaries (。！？；!?;~\n) once >= MinRunes,
//     falling back to comma only when a clause exceeds MaxClauseRunes (default 42).
//   - Optional MaxTotalRunes caps total emitted speech per turn to prevent runaway voice monologues.
type SentenceSplitter struct {
	MinRunes            int
	FirstClauseCommaMin int
	MaxClauseRunes      int
	MaxTotalRunes       int
	NaturalMode         bool

	buf          strings.Builder
	emittedCount int
	totalRunes   int
	capped       bool
}

// NewSentenceSplitter creates a SentenceSplitter with default minimum length of 6 runes.
func NewSentenceSplitter(minRunes int) *SentenceSplitter {
	if minRunes <= 0 {
		minRunes = 6
	}
	return &SentenceSplitter{MinRunes: minRunes}
}

// NewNaturalSentenceSplitter creates a natural prosody splitter that avoids 4-char comma chopping:
//   - firstClauseCommaMin: minimum runes before the very first clause can split on comma (default 10)
//   - maxTotalRunes: per-turn spoken character cap (0 = unlimited)
func NewNaturalSentenceSplitter(firstClauseCommaMin, maxTotalRunes int) *SentenceSplitter {
	if firstClauseCommaMin <= 0 {
		firstClauseCommaMin = 10
	}
	return &SentenceSplitter{
		MinRunes:            6,
		FirstClauseCommaMin: firstClauseCommaMin,
		MaxClauseRunes:      42,
		MaxTotalRunes:       maxTotalRunes,
		NaturalMode:         true,
	}
}

// Capped reports whether the splitter reached MaxTotalRunes and truncated further speech.
func (s *SentenceSplitter) Capped() bool {
	return s.capped
}

// Feed appends a streaming text delta and returns zero or more ready-to-speak sentences.
func (s *SentenceSplitter) Feed(chunk string) []string {
	if s.capped {
		return nil
	}
	var out []string
	for _, r := range chunk {
		if s.capped {
			break
		}
		s.buf.WriteRune(r)
		if !s.NaturalMode {
			if isSentenceBreak(r) {
				cur := strings.TrimSpace(s.buf.String())
				if utf8.RuneCountInString(cur) >= s.MinRunes {
					if emitted, ok := s.acceptClause(cur); ok {
						out = append(out, emitted)
					}
					s.buf.Reset()
				}
			}
			continue
		}

		cur := strings.TrimSpace(s.buf.String())
		rc := utf8.RuneCountInString(cur)
		shouldSplit := false
		if isStrongSentenceBreak(r) && rc >= s.MinRunes {
			shouldSplit = true
		} else if isCommaBreak(r) {
			firstMin := s.FirstClauseCommaMin
			if firstMin <= 0 {
				firstMin = 10
			}
			maxClause := s.MaxClauseRunes
			if maxClause <= 0 {
				maxClause = 42
			}
			if s.emittedCount == 0 && rc >= firstMin {
				shouldSplit = true
			} else if rc >= maxClause {
				shouldSplit = true
			}
		} else if s.MaxClauseRunes > 0 && rc >= s.MaxClauseRunes+16 {
			shouldSplit = true
		}
		if shouldSplit && cur != "" {
			if emitted, ok := s.acceptClause(cur); ok {
				out = append(out, emitted)
			}
			s.buf.Reset()
		}
	}
	return out
}

// Flush emits any remaining buffered text.
func (s *SentenceSplitter) Flush() string {
	rem := strings.TrimSpace(s.buf.String())
	s.buf.Reset()
	if rem == "" || s.capped {
		return ""
	}
	emitted, ok := s.acceptClause(rem)
	if !ok {
		return ""
	}
	return emitted
}

func (s *SentenceSplitter) acceptClause(clause string) (string, bool) {
	if s.capped || clause == "" {
		return "", false
	}
	if s.MaxTotalRunes > 0 {
		remaining := s.MaxTotalRunes - s.totalRunes
		if remaining <= 0 {
			s.capped = true
			return "", false
		}
		runes := []rune(clause)
		if len(runes) > remaining {
			clause = strings.TrimRight(string(runes[:remaining]), "，,、:：;； ")
			s.capped = true
			if clause == "" {
				return "", false
			}
			s.totalRunes += utf8.RuneCountInString(clause)
			s.emittedCount++
			return clause, true
		}
		s.totalRunes += len(runes)
		if s.totalRunes >= s.MaxTotalRunes {
			s.capped = true
		}
	}
	s.emittedCount++
	return clause, true
}

func isSentenceBreak(r rune) bool {
	switch r {
	case '。', '！', '？', '～', '，', '!', '?', '~', '\n':
		return true
	default:
		return false
	}
}

func isStrongSentenceBreak(r rune) bool {
	switch r {
	case '。', '！', '？', '；', '～', '!', '?', ';', '~', '\n':
		return true
	default:
		return false
	}
}

func isCommaBreak(r rune) bool {
	switch r {
	case '，', ',':
		return true
	default:
		return false
	}
}

// SplitSpeechClauses splits a complete text into natural, TTS-friendly clauses.
// When the whole text fits within maxRunes, it is returned as a single coherent clause.
// Longer texts split preferentially at strong sentence boundaries (。！？；!?; \n),
// packing adjacent sentences up to maxRunes, and only breaking at softer pauses (，,、：:)
// or hard limits when a single sentence exceeds maxRunes.
func SplitSpeechClauses(text string, maxRunes int) []string {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return nil
	}
	if maxRunes <= 0 {
		maxRunes = 36
	}
	if utf8.RuneCountInString(trimmed) <= maxRunes {
		return []string{trimmed}
	}

	var rawSentences []string
	var buf strings.Builder
	flushBuf := func() {
		if s := strings.TrimSpace(buf.String()); s != "" {
			rawSentences = append(rawSentences, s)
		}
		buf.Reset()
	}

	for _, r := range trimmed {
		if r == '\r' {
			continue
		}
		if r == '\n' {
			flushBuf()
			continue
		}
		buf.WriteRune(r)
		switch r {
		case '。', '！', '？', '；', '!', '?', ';':
			flushBuf()
		}
	}
	flushBuf()

	var pieces []string
	for _, sent := range rawSentences {
		if utf8.RuneCountInString(sent) <= maxRunes {
			pieces = append(pieces, sent)
			continue
		}
		// Split long sentence at commas/pauses or hard rune limit.
		softMin := maxRunes / 3
		if softMin < 10 {
			softMin = 10
		}
		var cur strings.Builder
		curRunes := 0
		for _, r := range sent {
			cur.WriteRune(r)
			curRunes++
			isSoft := r == '，' || r == ',' || r == '、' || r == '：' || r == ':'
			if (isSoft && curRunes >= softMin) || curRunes >= maxRunes {
				if part := strings.TrimSpace(cur.String()); part != "" {
					pieces = append(pieces, part)
				}
				cur.Reset()
				curRunes = 0
			}
		}
		if part := strings.TrimSpace(cur.String()); part != "" {
			pieces = append(pieces, part)
		}
	}

	// Greedily pack adjacent pieces up to maxRunes so multi-sentence texts do not
	// fragment into tiny utterances while still splitting cleanly on strong/soft boundaries.
	var out []string
	for _, piece := range pieces {
		if len(out) == 0 {
			out = append(out, piece)
			continue
		}
		joined := joinSpeechClauseParts(out[len(out)-1], piece)
		if utf8.RuneCountInString(joined) <= maxRunes {
			out[len(out)-1] = joined
		} else {
			out = append(out, piece)
		}
	}

	// Merge tiny trailing fragment (<= 5 runes) into the previous clause for smoother prosody.
	if len(out) >= 2 && utf8.RuneCountInString(out[len(out)-1]) <= 5 {
		out[len(out)-2] = joinSpeechClauseParts(out[len(out)-2], out[len(out)-1])
		out = out[:len(out)-1]
	}
	return out
}

func joinSpeechClauseParts(a, b string) string {
	if a == "" {
		return b
	}
	if b == "" {
		return a
	}
	lastA, _ := utf8.DecodeLastRuneInString(a)
	firstB, _ := utf8.DecodeRuneInString(b)
	switch lastA {
	case '。', '！', '？', '；', '，', '、', '：', '～':
		return a + b
	case '.', '!', '?', ';', ',', ':', '~':
		if firstB < utf8.RuneSelf {
			return a + " " + b
		}
		return a + b
	default:
		if lastA < utf8.RuneSelf || firstB < utf8.RuneSelf {
			return a + " " + b
		}
		return a + "\n" + b
	}
}
