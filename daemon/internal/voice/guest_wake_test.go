package voice

import (
	"slices"
	"testing"
)

func TestBuildGuestWakeAliasesMultiPackDynamic(t *testing.T) {
	// Pack 1: "Claude 大小姐" with emoji & parens
	aliases1 := BuildGuestWakeAliases(
		"🌸 Claude 大小姐 (优雅版)",
		"Claude 大小姐",
		"傲娇猫娘",
		"高冷学姐",
		[]string{"小可爱，搭档"},
	)
	for _, want := range []string{"Claude 大小姐", "Claude", "大小姐", "小可爱", "搭档", "小宠物", "桌宠", "小助手", "宠物"} {
		if !slices.Contains(aliases1, want) {
			t.Fatalf("expected alias %q in %v", want, aliases1)
		}
	}

	// Pack 2: "千问娘" -> derives both "千问娘" and "千问", never leaks Pack 1 names
	aliases2 := BuildGuestWakeAliases("千问娘", "千问娘", "甜美少女", "元气助手", nil)
	for _, want := range []string{"千问娘", "千问", "小宠物", "桌宠", "小助手"} {
		if !slices.Contains(aliases2, want) {
			t.Fatalf("expected alias %q in %v", want, aliases2)
		}
	}
	if slices.Contains(aliases2, "Claude") {
		t.Fatalf("aliases must be derived dynamically per pack, unexpected Claude in %v", aliases2)
	}
}

func TestMatchesGuestWakeLeadingWindowAndFillers(t *testing.T) {
	aliases := BuildGuestWakeAliases("千问娘", "千问娘", "甜美少女", "元气助手", []string{"小可爱"})

	// Leading filler + alias matches
	ok, kw := MatchesGuestWake("嘿，你好，千问帮我看一下今天天气", aliases)
	if !ok || kw != "千问" {
		t.Fatalf("expected match on 千问 after fillers, got ok=%v kw=%q", ok, kw)
	}

	// Universal pet term matches
	ok2, kw2 := MatchesGuestWake("请问一下，小宠物现在几点了？", aliases)
	if !ok2 || kw2 != "小宠物" {
		t.Fatalf("expected match on 小宠物, got ok=%v kw=%q", ok2, kw2)
	}

	// Mid-sentence background chatter beyond 14-rune leading window MUST NOT false-trigger!
	bgVideo := "今天我们一起来聊聊人工智能大模型的发展历史以及未来趋势顺便提一下千问这个产品"
	okBg, kwBg := MatchesGuestWake(bgVideo, aliases)
	if okBg {
		t.Fatalf("mid-sentence background chatter must NOT trigger guest wake, matched %q", kwBg)
	}

	// ASCII word-boundary protection ("hi" / "claude" must not match inside longer English words)
	claudeAliases := BuildGuestWakeAliases("Claude 大小姐", "Claude 大小姐", "", "", nil)
	okEng, kwEng := MatchesGuestWake("Hey, Claude 大小姐, help me check this PR", claudeAliases)
	if !okEng || kwEng != "Claude 大小姐" {
		t.Fatalf("expected longest match Claude 大小姐, got ok=%v kw=%q", okEng, kwEng)
	}
	okSub, kwSub := MatchesGuestWake("unclauded text here", claudeAliases)
	if okSub {
		t.Fatalf("ASCII alias must respect word boundaries, matched %q", kwSub)
	}
}
