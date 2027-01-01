package agy

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
)

const (
	CaptureModeCamera = "camera"
	CaptureModeScreen = "screen"
	CaptureModeAsk    = "ask"

	CaptureTargetActiveWindow  = "active_window"
	CaptureTargetFocusedScreen = "focused_screen"
	CaptureTargetAmbiguous     = "ambiguous"

	CaptureTimeoutAskMs    = 6000
	CaptureTimeoutScreenMs = 12000
	CaptureTimeoutCameraMs = 60000

	captureTempPrefix = "agy-pet-cap-"
)

var pngMagic = []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A}

// ImageAttachment carries an in-memory image payload for multimodal companion turns.
type ImageAttachment struct {
	MIMEType string
	Data     []byte
}

// VisionCompanionBackend extends companion backends with multimodal image turns.
type VisionCompanionBackend interface {
	SendVisionTurn(ctx context.Context, prompt string, images []ImageAttachment, onDelta func(delta string)) (convID string, err error)
}

// VisionIntentResult is the output of DetectVisionIntent.
type VisionIntentResult struct {
	NeedCapture     bool
	SuppressCapture bool
	Mode            string // "" | camera | screen | ask
	TargetHint      string // "" | active_window | focused_screen | ambiguous
	FramingTip      string
}

// CaptureTimeoutMs returns the locked expiration timeout (in ms) for a capture request mode.
func CaptureTimeoutMs(mode, _ string) int {
	switch strings.ToLower(strings.TrimSpace(mode)) {
	case CaptureModeAsk:
		return CaptureTimeoutAskMs
	case CaptureModeCamera:
		return CaptureTimeoutCameraMs
	case CaptureModeScreen:
		return CaptureTimeoutScreenMs
	default:
		return CaptureTimeoutAskMs
	}
}

// DetectImageMIME inspects image magic bytes and returns the canonical MIME type and file extension.
func DetectImageMIME(data []byte) (mimeType string, ext string, ok bool) {
	if len(data) >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
		return "image/jpeg", ".jpg", true
	}
	if len(data) >= len(pngMagic) && bytes.Equal(data[:len(pngMagic)], pngMagic) {
		return "image/png", ".png", true
	}
	return "", "", false
}

// NormalizeImageMIME validates both image magic bytes and optional declared MIME type (JPEG/PNG only).
func NormalizeImageMIME(declared string, data []byte) (mimeType string, ext string, ok bool) {
	detected, detExt, detOK := DetectImageMIME(data)
	if !detOK {
		return "", "", false
	}
	norm := strings.ToLower(strings.TrimSpace(declared))
	if norm == "" {
		return detected, detExt, true
	}
	switch norm {
	case "image/jpeg", "image/jpg":
		if detected != "image/jpeg" {
			return "", "", false
		}
		return "image/jpeg", ".jpg", true
	case "image/png":
		if detected != "image/png" {
			return "", "", false
		}
		return "image/png", ".png", true
	default:
		return "", "", false
	}
}

// DetectVisionIntent classifies whether userText explicitly opts out of capture,
// requests a camera photo, requests a screen capture, or is ambiguous and warrants an ask bar.
func DetectVisionIntent(userText string) VisionIntentResult {
	lower := strings.ToLower(strings.TrimSpace(userText))
	if lower == "" {
		return VisionIntentResult{}
	}

	negations := []string{
		"不要拍照", "别拍照", "不拍照", "不用拍照", "不用拍", "别拍", "不要拍",
		"别截屏", "不要截屏", "不截屏", "不用截屏",
		"别截图", "不要截图", "不截图", "不用截图",
		"别开摄像头", "不要开摄像头", "不开摄像头", "不用开摄像头", "别打开摄像头", "不要打开摄像头",
		"别看屏幕", "不要看屏幕", "不看屏幕",
		"别看图", "不要看图", "不用看图",
		"纯文字", "只用文字", "仅文字", "文字回复就行", "文字回答就行", "只要文字",
		"don't take a photo", "do not take a photo", "no camera", "no screenshot",
		"don't screenshot", "do not screenshot", "text only", "without screenshot",
	}
	for _, neg := range negations {
		if strings.Contains(lower, neg) {
			return VisionIntentResult{NeedCapture: false, SuppressCapture: true}
		}
	}

	cameraPhrases := []string{
		"拍一下", "拍张照", "拍个照", "拍一张", "拍照看", "拍照", "帮我拍", "拍下来",
		"看我手里", "看我手上", "手里这个", "手上这个", "手里拿的", "手上拿的", "手中这个",
		"镜头看", "摄像头看", "开摄像头", "打开摄像头", "举起来看", "举到镜头", "对着镜头",
		"照一下", "用镜头", "用摄像头",
		"take a photo", "take a picture", "use the camera", "open camera", "look at what i'm holding",
	}
	for _, kw := range cameraPhrases {
		if strings.Contains(lower, kw) {
			return VisionIntentResult{
				NeedCapture: true,
				Mode:        CaptureModeCamera,
				FramingTip:  cameraFramingTipForText(lower),
			}
		}
	}

	screenPhrases := []string{
		"截屏", "截图", "截个图", "截一下屏", "截一下图", "截张图",
		"看屏幕", "看下屏幕", "看一下屏幕", "看看屏幕", "屏幕上",
		"看这个报错", "看报错", "看下报错", "看一下报错", "看看报错", "看这个错误",
		"看当前窗口", "看这个窗口", "看下窗口", "看一下窗口",
		"看右边终端", "看左边窗口", "看右边窗口", "看左边终端",
		"看右边屏幕", "看左边屏幕", "看右屏", "看左屏", "看副屏", "看主屏",
		"看第二个屏幕", "看第二块屏", "看另一块屏", "看另一个屏", "看另一个屏幕",
		"看终端", "看界面", "看这个界面", "看画面", "看这个页面", "看下页面",
		"screenshot", "screen capture", "capture screen", "look at my screen", "check my screen", "see my screen",
	}
	for _, kw := range screenPhrases {
		if strings.Contains(lower, kw) {
			hint := inferScreenTargetHint(lower)
			return VisionIntentResult{
				NeedCapture: true,
				Mode:        CaptureModeScreen,
				TargetHint:  hint,
				FramingTip:  screenFramingTipForHint(lower, hint),
			}
		}
	}

	// Medium-confidence ambiguous visual requests: never open camera silently, show ask bar.
	askRejects := []string{
		"什么意思", "怎么用", "怎么写", "怎么实现", "怎么修", "这段代码", "这个函数", "这个文件",
		"这句话", "这个词", "这个变量", "这个概念", "这个配置", "日志里",
	}
	for _, rej := range askRejects {
		if strings.Contains(lower, rej) {
			return VisionIntentResult{}
		}
	}

	askPhrases := []string{
		"帮我看看这个", "看看这是什么", "看这是什么", "看下这是什么", "看一下这是什么",
		"这玩意是什么", "这东西是什么", "这是啥", "这是什么东西",
		"帮我瞧瞧", "帮我瞅瞅", "帮我认一下", "帮我辨认",
		"what is this", "can you look at this", "check this out",
	}
	for _, kw := range askPhrases {
		if strings.Contains(lower, kw) {
			return VisionIntentResult{
				NeedCapture: true,
				Mode:        CaptureModeAsk,
				TargetHint:  CaptureTargetAmbiguous,
				FramingTip:  "要我拍照看实物，还是截屏看当前屏幕？",
			}
		}
	}

	return VisionIntentResult{}
}

func cameraFramingTipForText(lower string) string {
	textKeywords := []string{
		"文字", "配料", "标签", "说明书", "小字", "成分", "保质期", "日期",
		"字", "二维码", "条码", "书页", "文档", "单据", "发票", "药盒", "包装",
		"text", "label", "ingredient", "manual", "receipt",
	}
	for _, kw := range textKeywords {
		if strings.Contains(lower, kw) {
			return "请把文字或标签正对镜头，保持光线充足、字迹清晰"
		}
	}
	return "请把物体放在画面中央，保持光线充足、避免逆光"
}

func inferScreenTargetHint(lower string) string {
	ambiguousKeywords := []string{
		"右边", "左边", "旁边", "另一", "副屏", "第二", "右屏", "左屏",
		"哪个屏", "哪块屏", "哪一屏", "那块屏", "那边", "其他窗口", "别的窗口",
		"other screen", "second screen", "left ", "right ", "another monitor",
	}
	for _, kw := range ambiguousKeywords {
		if strings.Contains(lower, kw) {
			return CaptureTargetAmbiguous
		}
	}

	windowKeywords := []string{
		"窗口", "报错", "错误", "终端", "页面", "界面", "编辑器", "弹窗",
		"window", "terminal", "error", "dialog",
	}
	for _, kw := range windowKeywords {
		if strings.Contains(lower, kw) {
			return CaptureTargetActiveWindow
		}
	}

	return CaptureTargetFocusedScreen
}

func screenFramingTipForHint(lower, hint string) string {
	if hint == CaptureTargetAmbiguous {
		return "请选择要截取的屏幕或窗口"
	}
	if strings.Contains(lower, "报错") || strings.Contains(lower, "错误") || strings.Contains(lower, "error") {
		return "将高亮截取当前报错窗口，拖拽可改选区"
	}
	if hint == CaptureTargetActiveWindow {
		return "将截取当前活跃窗口，可按 1/2 切屏或拖拽框选"
	}
	return "将截取当前焦点屏幕，可按 1/2 切屏或拖拽框选"
}

// CleanupStaleCaptureTempFiles safely removes leftover agy-pet-cap-*.jpg / .png
// temporary image files from os.TempDir(), skipping directories and symlinks.
func CleanupStaleCaptureTempFiles() int {
	return cleanupCaptureTempFilesInDir(os.TempDir())
}

func cleanupCaptureTempFilesInDir(dir string) int {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	removed := 0
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasPrefix(name, captureTempPrefix) {
			continue
		}
		lower := strings.ToLower(name)
		if !strings.HasSuffix(lower, ".jpg") && !strings.HasSuffix(lower, ".png") {
			continue
		}
		fullPath := filepath.Join(dir, name)
		info, err := os.Lstat(fullPath)
		if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
			continue
		}
		if err := os.Remove(fullPath); err == nil {
			removed++
		}
	}
	return removed
}
