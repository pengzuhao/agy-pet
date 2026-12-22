package control

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestContactStorePersistenceAndImport(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wechat_contacts.json")
	store, err := NewContactStore(path)
	if err != nil {
		t.Fatalf("NewContactStore failed: %v", err)
	}

	// Upsert creates a contact and enforces 0600 file permissions.
	c1, created, err := store.Upsert(WeChatContact{
		Name:    "中工-王卓阳",
		Aliases: []string{"卓阳", "王总", "卓阳"},
		Note:    "研发",
	})
	if err != nil || !created || c1.ID == "" {
		t.Fatalf("unexpected Upsert result: c1=%+v created=%v err=%v", c1, created, err)
	}
	if len(c1.Aliases) != 2 {
		t.Fatalf("expected deduplicated aliases, got %v", c1.Aliases)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat contacts file: %v", err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 perms, got %o", fi.Mode().Perm())
	}

	// Upsert by same case-insensitive name updates rather than duplicating.
	c1b, created, err := store.Upsert(WeChatContact{
		Name:    "中工-王卓阳",
		Aliases: []string{"卓阳", "小王"},
		Note:    "负责人",
	})
	if err != nil || created || c1b.ID != c1.ID || c1b.Note != "负责人" {
		t.Fatalf("expected update of existing contact, got c1b=%+v created=%v err=%v", c1b, created, err)
	}

	// Batch import merges aliases for existing contact and adds new contacts.
	added, updated, err := store.ImportText(`
# 注释行
中工-王卓阳 | 王工, wangzhuoyang
文件传输助手
Alice Chen | 爱丽丝, alice | 产品
`)
	if err != nil || added != 2 || updated != 1 {
		t.Fatalf("unexpected ImportText result: added=%d updated=%d err=%v", added, updated, err)
	}

	// Reload from disk verifies persistence.
	reloaded, err := NewContactStore(path)
	if err != nil {
		t.Fatalf("reload NewContactStore failed: %v", err)
	}
	if reloaded.Count() != 3 {
		t.Fatalf("expected 3 contacts after reload, got %d", reloaded.Count())
	}

	// Delete removes contact cleanly.
	if err := reloaded.Delete(c1.ID); err != nil {
		t.Fatalf("Delete failed: %v", err)
	}
	if reloaded.Count() != 2 {
		t.Fatalf("expected 2 contacts after delete, got %d", reloaded.Count())
	}
	if err := reloaded.Delete("wc-nonexistent"); err == nil {
		t.Fatalf("expected error deleting missing contact")
	}
}

func TestContactResolveHomophoneFuzzyPinyinAndSafety(t *testing.T) {
	store, err := NewContactStore("")
	if err != nil {
		t.Fatal(err)
	}
	_, _, err = store.ImportText(`
中工-王卓阳 | 卓阳
文件传输助手
李思思 | 思思
张伟
曾志伟
解晓东
单田芳
区瑞强
朴树
乐嘉
仇英
查良镛
林俊杰
陈奕迅
Alice Chen | 爱丽丝
王涛
汪滔
`)
	if err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		input         string
		wantMatched   bool
		wantCorrected bool
		wantAmbiguous bool
		wantCanonical string
		wantType      string
	}{
		// Exact / segment / alias
		{"文件传输助手", true, false, false, "文件传输助手", "exact"},
		{"王卓阳", true, true, false, "中工-王卓阳", "segment"},
		{"卓阳", true, true, false, "中工-王卓阳", "alias"},
		{"思思", true, true, false, "李思思", "alias"},

		// Exact homophones
		{"王卓扬", true, true, false, "中工-王卓阳", "homophone"},
		{"王桌阳", true, true, false, "中工-王卓阳", "homophone"},
		{"中工王卓扬", true, true, false, "中工-王卓阳", "homophone"},
		{"卓扬", true, true, false, "中工-王卓阳", "homophone"},
		{"文件传输住手", true, true, false, "文件传输助手", "homophone"},
		{"张玮", true, true, false, "张伟", "homophone"},
		{"林骏杰", true, true, false, "林俊杰", "homophone"},
		{"陈以勋", true, true, false, "陈奕迅", "homophone"},
		{"爱力斯", true, true, false, "Alice Chen", "homophone"},

		// Polyphone surnames
		{"谢晓东", true, true, false, "解晓东", "homophone"},
		{"增志伟", true, true, false, "曾志伟", "homophone"},
		{"郑志伟", true, true, false, "曾志伟", "fuzzy_pinyin"},
		{"欧瑞强", true, true, false, "区瑞强", "homophone"},
		{"山天芳", true, true, false, "单田芳", "homophone"},
		{"瓢树", true, true, false, "朴树", "homophone"},
		{"月嘉", true, true, false, "乐嘉", "homophone"},
		{"秋英", true, true, false, "仇英", "homophone"},
		{"扎良镛", true, true, false, "查良镛", "homophone"},

		// Fuzzy Mandarin pinyin & ASCII pinyin input
		{"王左洋", true, true, false, "中工-王卓阳", "fuzzy_pinyin"},
		{"林俊节", true, true, false, "林俊杰", "homophone"},
		{"wangzhuoyang", true, true, false, "中工-王卓阳", "pinyin_input"},
		{"wang zhuo yang", true, true, false, "中工-王卓阳", "pinyin_input"},
		{"wangzuoyang", true, true, false, "中工-王卓阳", "fuzzy_pinyin"},

		// Conservative edit distance (>=3 syllables, matching surname)
		{"王兆阳", true, true, false, "中工-王卓阳", "edit_distance"},
		{"陈义顺", true, true, false, "陈奕迅", "edit_distance"},

		// Exact literal beats homophone when both Wang Tao contacts exist
		{"王涛", true, false, false, "王涛", "exact"},
		{"汪滔", true, false, false, "汪滔", "exact"},

		// Ambiguous homophone MUST NOT blindly pick one contact
		{"王滔", true, false, true, "王滔", "homophone"},

		// Non-matches & safety guards
		{"李四", false, false, false, "李四", ""},
		{"张三", false, false, false, "张三", ""},
		{"王", false, false, false, "王", ""},
		{"wzy", false, false, false, "wzy", ""},
		{"Bob", false, false, false, "Bob", ""},
	}

	for _, tc := range cases {
		got := store.Resolve(tc.input)
		if got.Matched != tc.wantMatched || got.Corrected != tc.wantCorrected || got.Ambiguous != tc.wantAmbiguous || got.Canonical != tc.wantCanonical {
			t.Errorf("Resolve(%q) = matched=%v corrected=%v ambiguous=%v canonical=%q type=%q conf=%.3f reason=%q; want matched=%v corrected=%v ambiguous=%v canonical=%q type=%q",
				tc.input, got.Matched, got.Corrected, got.Ambiguous, got.Canonical, got.MatchType, got.Confidence, got.Reason,
				tc.wantMatched, tc.wantCorrected, tc.wantAmbiguous, tc.wantCanonical, tc.wantType)
			continue
		}
		if tc.wantType != "" && got.MatchType != tc.wantType {
			t.Errorf("Resolve(%q) matchType=%q, want %q (conf=%.3f, candidates=%+v)", tc.input, got.MatchType, tc.wantType, got.Confidence, got.Candidates)
		}
		if tc.wantAmbiguous && !strings.Contains(got.Reason, "王涛") {
			t.Errorf("Resolve(%q) ambiguous reason missing candidates: %q", tc.input, got.Reason)
		}
	}
}

func TestIsWeChatApp(t *testing.T) {
	for _, app := range []string{"微信", "WeChat", "wechat", " WECHAT "} {
		if !IsWeChatApp(app) {
			t.Errorf("expected IsWeChatApp(%q)=true", app)
		}
	}
	for _, app := range []string{"飞书", "Feishu", "Safari", "企业微信", "WeCom"} {
		if IsWeChatApp(app) {
			t.Errorf("expected IsWeChatApp(%q)=false", app)
		}
	}
}
