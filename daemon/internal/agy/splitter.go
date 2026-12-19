package agy

import (
	"strings"
	"unicode/utf8"
)

// SentenceSplitter incrementally splits streaming Chinese/mixed text into natural
// spoken clauses at punctuation boundaries (！/？/。/～/，/!/?/\n) when at least
// MinRunes characters have accumulated (default 6).
type SentenceSplitter struct {
	MinRunes int
	buf      strings.Builder
}

// NewSentenceSplitter creates a SentenceSplitter with default minimum length of 6 runes.
func NewSentenceSplitter(minRunes int) *SentenceSplitter {
	if minRunes <= 0 {
		minRunes = 6
	}
	return &SentenceSplitter{MinRunes: minRunes}
}

// Feed appends a streaming text delta and returns zero or more ready-to-speak sentences.
func (s *SentenceSplitter) Feed(chunk string) []string {
	var out []string
	for _, r := range chunk {
		s.buf.WriteRune(r)
		if isSentenceBreak(r) {
			cur := strings.TrimSpace(s.buf.String())
			if utf8.RuneCountInString(cur) >= s.MinRunes {
				out = append(out, cur)
				s.buf.Reset()
			}
		}
	}
	return out
}

// Flush emits any remaining buffered text.
func (s *SentenceSplitter) Flush() string {
	rem := strings.TrimSpace(s.buf.String())
	s.buf.Reset()
	return rem
}

func isSentenceBreak(r rune) bool {
	switch r {
	case '。', '！', '？', '～', '，', '!', '?', '~', '\n':
		return true
	default:
		return false
	}
}

// SplitSpeechClauses splits a complete text into natural, TTS-friendly clauses.
// It prefers splitting at strong sentence boundaries (。！？；!?; \n), and only splits
// at softer pauses (，,) or hard limits when a clause exceeds maxRunes.
func SplitSpeechClauses(text string, maxRunes int) []string {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return nil
	}
	if maxRunes <= 0 {
		maxRunes = 36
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

	var out []string
	for _, sent := range rawSentences {
		if utf8.RuneCountInString(sent) <= maxRunes {
			out = append(out, sent)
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
					out = append(out, part)
				}
				cur.Reset()
				curRunes = 0
			}
		}
		if part := strings.TrimSpace(cur.String()); part != "" {
			out = append(out, part)
		}
	}

	// Merge tiny trailing fragment (<= 5 runes) into the previous clause for smoother prosody.
	if len(out) >= 2 && utf8.RuneCountInString(out[len(out)-1]) <= 5 {
		out[len(out)-2] = out[len(out)-2] + out[len(out)-1]
		out = out[:len(out)-1]
	}
	return out
}
