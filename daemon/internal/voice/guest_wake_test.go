package voice

import (
	"slices"
	"testing"
)

func TestBuildGuestWakeAliasesStrictFiltering(t *testing.T) {
	// Pack 1: "Claude 大小姐" with emoji & parens + descriptive voice/persona names
	aliases1 := BuildGuestWakeAliases(
		"🌸 Claude 大小姐 (优雅版)",
		"Claude 大小姐",
		"傲娇猫娘",
		"高冷学姐",
		[]string{"小可爱，搭档"},
	)
	for _, want := range []string{"Claude 大小姐", "小可爱", "搭档", "小宠物", "桌宠"} {
		if !slices.Contains(aliases1, want) {
			t.Fatalf("expected explicit alias %q in %v", want, aliases1)
		}
	}
	// Broad words, bare model names, and voice/persona adjectives MUST NOT appear.
	for _, forbidden := range []string{"宠物", "小助手", "Claude", "大小姐", "傲娇", "软萌", "高冷", "学姐", "猫娘", "GPT", "Gemini", "豆包", "千问"} {
		if slices.Contains(aliases1, forbidden) {
			t.Fatalf("forbidden broad/model/adjective alias %q leaked into %v", forbidden, aliases1)
		}
	}

	// Pack 2: "千问娘" keeps full explicit call-name "千问娘", NEVER strips to bare "千问" or leaks Pack 1 names.
	aliases2 := BuildGuestWakeAliases("千问娘", "千问娘", "软萌甜妹", "元气助手", nil)
	for _, want := range []string{"千问娘", "小宠物", "桌宠"} {
		if !slices.Contains(aliases2, want) {
			t.Fatalf("expected alias %q in %v", want, aliases2)
		}
	}
	for _, forbidden := range []string{"千问", "软萌", "元气", "助手", "小助手", "宠物", "Claude", "Claude 大小姐"} {
		if slices.Contains(aliases2, forbidden) {
			t.Fatalf("unexpected broad/leaked alias %q in %v", forbidden, aliases2)
		}
	}

	// Pack 3: bare model name as pack name is also blocked from default aliases unless user adds custom alias.
	aliases3 := BuildGuestWakeAliases("Gemini", "GPT", "豆包", "傲娇", nil)
	for _, forbidden := range []string{"Gemini", "GPT", "豆包", "傲娇"} {
		if slices.Contains(aliases3, forbidden) {
			t.Fatalf("bare model/adjective %q must be blocked from default aliases, got %v", forbidden, aliases3)
		}
	}
}

func TestMatchesGuestWakeStrictSentenceStartBoundary(t *testing.T) {
	aliases := BuildGuestWakeAliases("千问娘", "千问娘", "甜美少女", "元气助手", []string{"小可爱"})

	// Sentence-start after brief greeting fillers MUST match explicit alias
	ok, kw := MatchesGuestWake("嘿，你好，千问娘帮我看一下今天天气", aliases)
	if !ok || kw != "千问娘" {
		t.Fatalf("expected match on 千问娘 at sentence start after fillers, got ok=%v kw=%q", ok, kw)
	}

	// Universal explicit pet term at sentence start matches
	ok2, kw2 := MatchesGuestWake("请问一下，小宠物现在几点了？", aliases)
	if !ok2 || kw2 != "小宠物" {
		t.Fatalf("expected match on 小宠物 at sentence start, got ok=%v kw=%q", ok2, kw2)
	}

	// Mid-sentence mention EVEN within the first 14 runes MUST NOT trigger guest wake!
	for _, midSentence := range []string{
		"刚才聊到千问娘的时候",
		"我觉得小宠物挺可爱的",
		"今天写了个桌宠功能",
		"今天我们一起来聊聊人工智能大模型的发展历史顺便提一下千问娘",
		"你觉得千问和豆包哪个好",
	} {
		if matched, matchedKW := MatchesGuestWake(midSentence, aliases); matched {
			t.Fatalf("mid-sentence utterance %q must NOT trigger guest wake, matched %q", midSentence, matchedKW)
		}
	}

	// Multi-token mixed ASCII+CJK alias at sentence start matches, and ASCII word-boundary holds for custom ASCII alias.
	claudeAliases := BuildGuestWakeAliases("Claude 大小姐", "Claude 大小姐", "", "", []string{"Jarvis"})
	okEng, kwEng := MatchesGuestWake("Hey, Claude 大小姐, help me check this PR", claudeAliases)
	if !okEng || kwEng != "Claude 大小姐" {
		t.Fatalf("expected match Claude 大小姐 at sentence start, got ok=%v kw=%q", okEng, kwEng)
	}
	if okMid, kwMid := MatchesGuestWake("we talked about Claude 大小姐 earlier", claudeAliases); okMid {
		t.Fatalf("mid-sentence Claude 大小姐 must NOT match, got %q", kwMid)
	}
	if okJ, kwJ := MatchesGuestWake("Hey, Jarvis, check the logs", claudeAliases); !okJ || kwJ != "Jarvis" {
		t.Fatalf("expected custom ASCII alias Jarvis at sentence start, got ok=%v kw=%q", okJ, kwJ)
	}
	if okPrefix, kwPrefix := MatchesGuestWake("Jarvison is a surname", claudeAliases); okPrefix {
		t.Fatalf("ASCII alias must respect trailing word boundary, matched %q", kwPrefix)
	}
	if okSub, kwSub := MatchesGuestWake("unjarvised text here", claudeAliases); okSub {
		t.Fatalf("ASCII alias must not match mid-word, matched %q", kwSub)
	}
}
