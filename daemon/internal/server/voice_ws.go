package server

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

	wsOpContinuation byte = 0x0
	wsOpText         byte = 0x1
	wsOpBinary       byte = 0x2
	wsOpClose        byte = 0x8
	wsOpPing         byte = 0x9
	wsOpPong         byte = 0xA

	wsMaxPayloadBytes   = 2 << 20 // 2 MiB
	wsClientSendQueue   = 256
	wsDefaultPingPeriod = 20 * time.Second
	wsDefaultPongWait   = 45 * time.Second
	wsWriteTimeout      = 5 * time.Second
)

var (
	voiceEventSeq      atomic.Uint64
	errWSPongQueueFull = errors.New("send queue full for pong")
)

func formatWSReadDisconnectReason(err error, pongWait time.Duration) string {
	if err == nil {
		return "unknown"
	}
	if errors.Is(err, errWSPongQueueFull) {
		return "send queue full (pong)"
	}
	var netErr net.Error
	if errors.Is(err, os.ErrDeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
		return fmt.Sprintf("read timeout (pongWait=%s)", pongWait)
	}
	if errors.Is(err, io.EOF) {
		return "client EOF"
	}
	if errors.Is(err, io.ErrUnexpectedEOF) {
		return "client unexpected EOF"
	}
	if errors.Is(err, net.ErrClosed) {
		return "connection closed"
	}
	return fmt.Sprintf("read error: %v", err)
}

func formatWSWriteDisconnectReason(opcode byte, err error) string {
	var netErr net.Error
	if errors.Is(err, os.ErrDeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
		return fmt.Sprintf("write timeout (op=0x%x)", opcode)
	}
	return fmt.Sprintf("write error (op=0x%x): %v", opcode, err)
}

func formatWSCloseReason(payload []byte) string {
	if len(payload) < 2 {
		return "client close frame"
	}
	code := binary.BigEndian.Uint16(payload[:2])
	if len(payload) == 2 {
		return fmt.Sprintf("client close frame (code=%d)", code)
	}
	text := strings.TrimSpace(string(payload[2:]))
	if len(text) > 80 {
		text = text[:80]
	}
	if text == "" {
		return fmt.Sprintf("client close frame (code=%d)", code)
	}
	return fmt.Sprintf("client close frame (code=%d reason=%q)", code, text)
}

func nextVoiceEventID(prefix string) string {
	return fmt.Sprintf("%s-%d", prefix, voiceEventSeq.Add(1))
}

// ComputeWebSocketAccept computes the RFC 6455 Sec-WebSocket-Accept header value.
func ComputeWebSocketAccept(key string) string {
	h := sha1.New()
	_, _ = h.Write([]byte(strings.TrimSpace(key) + wsGUID))
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

// WriteWSFrame writes a single complete RFC 6455 WebSocket frame (FIN=1).
func WriteWSFrame(w io.Writer, opcode byte, payload []byte, masked bool, maskKey [4]byte) error {
	var hdr [14]byte
	hdr[0] = 0x80 | (opcode & 0x0F)
	n := len(payload)
	idx := 2
	maskBit := byte(0)
	if masked {
		maskBit = 0x80
	}
	switch {
	case n < 126:
		hdr[1] = maskBit | byte(n)
	case n <= 65535:
		hdr[1] = maskBit | 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		idx = 4
	default:
		hdr[1] = maskBit | 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		idx = 10
	}
	if masked {
		copy(hdr[idx:idx+4], maskKey[:])
		idx += 4
	}
	if _, err := w.Write(hdr[:idx]); err != nil {
		return err
	}
	if n == 0 {
		return nil
	}
	if !masked {
		_, err := w.Write(payload)
		return err
	}
	maskedBuf := make([]byte, n)
	for i := 0; i < n; i++ {
		maskedBuf[i] = payload[i] ^ maskKey[i%4]
	}
	_, err := w.Write(maskedBuf)
	return err
}

// ReadWSFrame reads a complete RFC 6455 message (handling fragmented continuation frames,
// masking, and interleaved Ping/Pong control frames without discarding in-progress fragments).
func ReadWSFrame(r *bufio.Reader, maxPayload int) (byte, []byte, error) {
	return ReadWSFrameWithControl(r, maxPayload, nil)
}

// ReadWSFrameWithControl reads a complete RFC 6455 message while invoking onControl for any
// Ping/Pong control frames interleaved inside a fragmented data message so the assembled
// data message is preserved intact.
func ReadWSFrameWithControl(r *bufio.Reader, maxPayload int, onControl func(opcode byte, payload []byte) error) (byte, []byte, error) {
	if maxPayload <= 0 {
		maxPayload = wsMaxPayloadBytes
	}
	var msgOpcode byte
	var assembled []byte

	for {
		var hdr [2]byte
		if _, err := io.ReadFull(r, hdr[:]); err != nil {
			return 0, nil, err
		}
		fin := (hdr[0] & 0x80) != 0
		opcode := hdr[0] & 0x0F
		masked := (hdr[1] & 0x80) != 0
		length := uint64(hdr[1] & 0x7F)

		if opcode >= 0x8 {
			if !fin {
				return 0, nil, errors.New("fragmented websocket control frame")
			}
			if length > 125 {
				return 0, nil, errors.New("websocket control frame payload exceeds 125 bytes")
			}
		}

		switch length {
		case 126:
			var ext [2]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return 0, nil, err
			}
			length = uint64(binary.BigEndian.Uint16(ext[:]))
		case 127:
			var ext [8]byte
			if _, err := io.ReadFull(r, ext[:]); err != nil {
				return 0, nil, err
			}
			length = binary.BigEndian.Uint64(ext[:])
		}
		if length > uint64(maxPayload) || (opcode < 0x8 && uint64(len(assembled))+length > uint64(maxPayload)) {
			return 0, nil, errors.New("websocket frame exceeds max payload size")
		}

		var maskKey [4]byte
		if masked {
			if _, err := io.ReadFull(r, maskKey[:]); err != nil {
				return 0, nil, err
			}
		}

		payload := make([]byte, int(length))
		if length > 0 {
			if _, err := io.ReadFull(r, payload); err != nil {
				return 0, nil, err
			}
			if masked {
				for i := range payload {
					payload[i] ^= maskKey[i%4]
				}
			}
		}

		// Control frames (ping/pong/close) may appear inline between fragments per RFC 6455 §5.4.
		if opcode >= 0x8 {
			if msgOpcode == 0 || opcode == wsOpClose {
				return opcode, payload, nil
			}
			// Interleaved Ping/Pong inside an in-progress fragmented data message:
			// handle via callback and continue assembling the fragmented message.
			if onControl != nil {
				if err := onControl(opcode, payload); err != nil {
					return 0, nil, err
				}
			}
			continue
		}

		if msgOpcode == 0 {
			if opcode == wsOpContinuation {
				return 0, nil, errors.New("unexpected continuation frame without initial data frame")
			}
			msgOpcode = opcode
		} else if opcode != wsOpContinuation {
			return 0, nil, errors.New("unexpected non-continuation opcode during fragmented message")
		}
		assembled = append(assembled, payload...)
		if fin {
			return msgOpcode, assembled, nil
		}
	}
}

type wsOutboundFrame struct {
	opcode  byte
	payload []byte
}

type voiceWSClient struct {
	conn      net.Conn
	hub       *voiceWSHub
	sendMu    sync.Mutex
	sendBuf   [wsClientSendQueue]wsOutboundFrame
	sendHead  int
	sendCount int
	sendWake  chan struct{}
	done      chan struct{}
	closeOnce sync.Once
}

func newVoiceWSClient(conn net.Conn, hub *voiceWSHub) *voiceWSClient {
	return &voiceWSClient{
		conn:     conn,
		hub:      hub,
		sendWake: make(chan struct{}, 1),
		done:     make(chan struct{}),
	}
}

func (c *voiceWSClient) enqueue(opcode byte, payload []byte) bool {
	select {
	case <-c.done:
		return false
	default:
	}
	var cp []byte
	if len(payload) > 0 {
		cp = make([]byte, len(payload))
		copy(cp, payload)
	}

	c.sendMu.Lock()
	select {
	case <-c.done:
		c.sendMu.Unlock()
		return false
	default:
	}
	if c.sendCount >= len(c.sendBuf) {
		c.sendMu.Unlock()
		// Outbound buffer full (slow/stalled client): signal eviction so other clients never block.
		return false
	}
	tail := (c.sendHead + c.sendCount) % len(c.sendBuf)
	c.sendBuf[tail] = wsOutboundFrame{opcode: opcode, payload: cp}
	c.sendCount++
	c.sendMu.Unlock()

	select {
	case c.sendWake <- struct{}{}:
	default:
	}
	return true
}

func (c *voiceWSClient) popNext() (wsOutboundFrame, bool) {
	c.sendMu.Lock()
	if c.sendCount == 0 {
		c.sendMu.Unlock()
		return wsOutboundFrame{}, false
	}
	frame := c.sendBuf[c.sendHead]
	c.sendBuf[c.sendHead] = wsOutboundFrame{}
	c.sendHead = (c.sendHead + 1) % len(c.sendBuf)
	c.sendCount--
	if c.sendCount == 0 {
		c.sendHead = 0
	}
	c.sendMu.Unlock()
	return frame, true
}

// dropPendingPCM removes all queued binary PCM frames while preserving non-binary
// control frames (text JSON events, ping/pong, close) in exact FIFO order.
func (c *voiceWSClient) dropPendingPCM() int {
	c.sendMu.Lock()
	defer c.sendMu.Unlock()

	if c.sendCount == 0 {
		return 0
	}
	n := len(c.sendBuf)
	writePos := c.sendHead
	kept := 0
	dropped := 0
	for i := 0; i < c.sendCount; i++ {
		readPos := (c.sendHead + i) % n
		frame := c.sendBuf[readPos]
		c.sendBuf[readPos] = wsOutboundFrame{}
		if frame.opcode == wsOpBinary {
			dropped++
			continue
		}
		c.sendBuf[writePos] = frame
		writePos = (writePos + 1) % n
		kept++
	}
	c.sendCount = kept
	if c.sendCount == 0 {
		c.sendHead = 0
	}
	return dropped
}

func (c *voiceWSClient) runWriter(pingInterval time.Duration) {
	if pingInterval <= 0 {
		pingInterval = wsDefaultPingPeriod
	}
	ticker := time.NewTicker(pingInterval)
	defer ticker.Stop()

	for {
		for {
			select {
			case <-c.done:
				return
			default:
			}
			frame, ok := c.popNext()
			if !ok {
				break
			}
			_ = c.conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
			if err := WriteWSFrame(c.conn, frame.opcode, frame.payload, false, [4]byte{}); err != nil {
				if c.hub != nil {
					c.hub.removeWithReason(c, formatWSWriteDisconnectReason(frame.opcode, err))
				} else {
					c.close()
				}
				return
			}
		}

		select {
		case <-c.done:
			return
		case <-c.sendWake:
		case <-ticker.C:
			_ = c.conn.SetWriteDeadline(time.Now().Add(wsWriteTimeout))
			if err := WriteWSFrame(c.conn, wsOpPing, nil, false, [4]byte{}); err != nil {
				if c.hub != nil {
					c.hub.removeWithReason(c, formatWSWriteDisconnectReason(wsOpPing, err))
				} else {
					c.close()
				}
				return
			}
		}
	}
}

func (c *voiceWSClient) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		_ = c.conn.Close()
		c.sendMu.Lock()
		n := len(c.sendBuf)
		for i := 0; i < c.sendCount; i++ {
			c.sendBuf[(c.sendHead+i)%n] = wsOutboundFrame{}
		}
		c.sendHead = 0
		c.sendCount = 0
		c.sendMu.Unlock()
	})
}

type voiceWSHub struct {
	mu           sync.RWMutex
	clients      map[*voiceWSClient]struct{}
	pingInterval time.Duration
	pongWait     time.Duration
}

func newVoiceWSHub() *voiceWSHub {
	return &voiceWSHub{
		clients:      make(map[*voiceWSClient]struct{}),
		pingInterval: wsDefaultPingPeriod,
		pongWait:     wsDefaultPongWait,
	}
}

func (h *voiceWSHub) setHeartbeatForTest(pingInterval, pongWait time.Duration) {
	h.mu.Lock()
	if pingInterval > 0 {
		h.pingInterval = pingInterval
	}
	if pongWait > 0 {
		h.pongWait = pongWait
	}
	h.mu.Unlock()
}

func (h *voiceWSHub) heartbeatTimings() (pingInterval, pongWait time.Duration) {
	h.mu.RLock()
	pingInterval = h.pingInterval
	pongWait = h.pongWait
	h.mu.RUnlock()
	if pingInterval <= 0 {
		pingInterval = wsDefaultPingPeriod
	}
	if pongWait <= 0 {
		pongWait = wsDefaultPongWait
	}
	return pingInterval, pongWait
}

func (h *voiceWSHub) add(c *voiceWSClient) {
	h.mu.Lock()
	h.clients[c] = struct{}{}
	count := len(h.clients)
	pingInterval := h.pingInterval
	h.mu.Unlock()
	if pingInterval <= 0 {
		pingInterval = wsDefaultPingPeriod
	}
	log.Printf("voice ws: client connected (clients=%d)", count)
	go c.runWriter(pingInterval)
}

func (h *voiceWSHub) remove(c *voiceWSClient) {
	h.removeWithReason(c, "")
}

func (h *voiceWSHub) removeWithReason(c *voiceWSClient, reason string) {
	h.mu.Lock()
	_, existed := h.clients[c]
	if existed {
		delete(h.clients, c)
	}
	count := len(h.clients)
	h.mu.Unlock()
	c.close()
	if existed {
		if reason != "" {
			log.Printf("voice ws: client disconnected (reason=%s, clients=%d)", reason, count)
		} else {
			log.Printf("voice ws: client disconnected (clients=%d)", count)
		}
	}
}

// DropPendingPCM flushes queued binary PCM frames from all connected WS clients
// while preserving non-binary control frames, returning total dropped frames.
func (h *voiceWSHub) DropPendingPCM() int {
	if h == nil {
		return 0
	}
	h.mu.RLock()
	if len(h.clients) == 0 {
		h.mu.RUnlock()
		return 0
	}
	targets := make([]*voiceWSClient, 0, len(h.clients))
	for c := range h.clients {
		targets = append(targets, c)
	}
	h.mu.RUnlock()

	dropped := 0
	for _, c := range targets {
		dropped += c.dropPendingPCM()
	}
	return dropped
}

// FlushBinaryFrames flushes queued binary PCM frames from all connected WS clients.
func (h *voiceWSHub) FlushBinaryFrames() int {
	return h.DropPendingPCM()
}

func (h *voiceWSHub) HasClients() bool {
	if h == nil {
		return false
	}
	h.mu.RLock()
	n := len(h.clients)
	h.mu.RUnlock()
	return n > 0
}

func (h *voiceWSHub) BroadcastJSON(v any) {
	if h == nil {
		return
	}
	data, err := json.Marshal(v)
	if err != nil {
		return
	}
	h.broadcastFrame(wsOpText, data)
}

func (h *voiceWSHub) BroadcastPCM(pcm []byte) {
	if h == nil || len(pcm) == 0 {
		return
	}
	h.broadcastFrame(wsOpBinary, pcm)
}

func (h *voiceWSHub) broadcastFrame(opcode byte, payload []byte) {
	h.mu.RLock()
	if len(h.clients) == 0 {
		h.mu.RUnlock()
		return
	}
	targets := make([]*voiceWSClient, 0, len(h.clients))
	for c := range h.clients {
		targets = append(targets, c)
	}
	h.mu.RUnlock()

	var slow []*voiceWSClient
	for _, c := range targets {
		if !c.enqueue(opcode, payload) {
			slow = append(slow, c)
		}
	}
	if len(slow) > 0 {
		evicted := 0
		h.mu.Lock()
		for _, c := range slow {
			if _, existed := h.clients[c]; existed {
				delete(h.clients, c)
				evicted++
			}
		}
		count := len(h.clients)
		h.mu.Unlock()
		for _, c := range slow {
			c.close()
		}
		if evicted > 0 {
			log.Printf("voice ws: evicted slow clients=%d (clients=%d)", evicted, count)
		}
	}
}

func (h *voiceWSHub) Close() {
	if h == nil {
		return
	}
	h.mu.Lock()
	targets := make([]*voiceWSClient, 0, len(h.clients))
	for c := range h.clients {
		targets = append(targets, c)
	}
	clear(h.clients)
	h.mu.Unlock()
	for _, c := range targets {
		c.close()
	}
	if len(targets) > 0 {
		log.Printf("voice ws: hub closed (disconnected=%d)", len(targets))
	}
}

// Deduplicated dual-transport voice event emitters (shared monotonic eventId + gen across SSE & /ws/voice).
func (s *Server) emitVoiceAudioStop(reason string, gen uint64) int {
	droppedPCM := 0
	if s.voiceWS != nil {
		droppedPCM = s.voiceWS.DropPendingPCM()
	}
	eventID := nextVoiceEventID("stop")
	s.broadcastEvent("audio_stop", model.AudioStopEvent{
		EventID: eventID,
		Gen:     gen,
		Reason:  reason,
	})
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":     "audio_stop",
			"event_id": eventID,
			"eventId":  eventID,
			"gen":      gen,
			"reason":   reason,
		})
	}
	return droppedPCM
}

func (s *Server) emitVoiceDetailCard(card model.VoiceDetailCardEvent) {
	if strings.TrimSpace(card.ID) == "" {
		card.ID = fmt.Sprintf("card-%d", s.cardSeq.Add(1))
	}
	s.broadcastEvent("voice_detail_card", card)
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":          "detail_card",
			"event_id":      card.ID,
			"eventId":       card.ID,
			"id":            card.ID,
			"gen":           card.Gen,
			"level":         card.Level,
			"title":         card.Title,
			"voice_summary": card.VoiceSummary,
			"markdown_body": card.MarkdownBody,
			"timestamp":     card.Timestamp,
		})
	}
}

func (s *Server) emitVoiceDegraded(reason, provider, fallback string, gen uint64) {
	eventID := nextVoiceEventID("deg")
	payload := map[string]any{
		"type":     "degraded",
		"event_id": eventID,
		"eventId":  eventID,
		"gen":      gen,
		"reason":   reason,
		"provider": provider,
		"fallback": fallback,
	}
	s.broadcastEvent("voice_degraded", payload)
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(payload)
	}
}

func (s *Server) emitVoiceTurnDoneEvent(gen uint64, hasAudio bool, route string) {
	if s.voiceGen.Load() != gen {
		return
	}
	eventID := nextVoiceEventID("done")
	s.broadcastEvent("voice_turn_done", model.VoiceTurnDoneEvent{
		EventID:  eventID,
		Gen:      gen,
		HasAudio: hasAudio,
		Route:    route,
	})
	if s.voiceWS != nil {
		s.voiceWS.BroadcastJSON(map[string]any{
			"type":      "voice_turn_done",
			"event_id":  eventID,
			"eventId":   eventID,
			"gen":       gen,
			"hasAudio":  hasAudio,
			"has_audio": hasAudio,
			"route":     route,
		})
	}
}

type wsClientUplinkMsg struct {
	Type              string `json:"type"` // abort | played_progress | keepalive
	Gen               uint64 `json:"gen,omitempty"`
	PlayedMs          int    `json:"played_ms,omitempty"`
	SpokenChars       int    `json:"spoken_chars,omitempty"`
	PartialSpokenText string `json:"partial_spoken_text,omitempty"`
	Reason            string `json:"reason,omitempty"`
}

// handleVoiceWS upgrades GET /ws/voice using pure stdlib RFC 6455 WebSocket handshake.
// Downlink: binary 24kHz mono PCM16 frames + JSON control events (stream_tts_start, stream_tts_end, detail_card, voice_turn_done, degraded, audio_stop).
// Uplink: JSON control frames (abort, played_progress, keepalive).
func (s *Server) handleVoiceWS(w http.ResponseWriter, r *http.Request) {
	if !strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") ||
		!headerContainsToken(r.Header.Get("Connection"), "upgrade") {
		writeError(w, http.StatusUpgradeRequired, "websocket upgrade required")
		return
	}
	wsKey := strings.TrimSpace(r.Header.Get("Sec-WebSocket-Key"))
	if wsKey == "" {
		writeError(w, http.StatusBadRequest, "missing Sec-WebSocket-Key")
		return
	}
	if origin := strings.TrimSpace(r.Header.Get("Origin")); origin != "" && !isAllowedOrigin(origin) {
		writeError(w, http.StatusForbidden, "forbidden origin")
		return
	}

	hj, ok := w.(http.Hijacker)
	if !ok {
		writeError(w, http.StatusInternalServerError, "websocket hijack unsupported")
		return
	}
	conn, rw, err := hj.Hijack()
	if err != nil {
		return
	}

	accept := ComputeWebSocketAccept(wsKey)
	resp := fmt.Sprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept,
	)
	if _, err := rw.WriteString(resp); err != nil {
		_ = conn.Close()
		return
	}
	if err := rw.Flush(); err != nil {
		_ = conn.Close()
		return
	}

	s.serveVoiceWSConn(conn, rw.Reader)
}

func (s *Server) serveVoiceWSConn(conn net.Conn, reader *bufio.Reader) {
	if reader == nil {
		reader = bufio.NewReader(conn)
	}

	// Enqueue initial handshake hello frame before registering in hub so it is always first,
	// while ensuring HasClients() is already true by the time the peer receives hello.
	hello, _ := json.Marshal(map[string]any{
		"type":        "hello",
		"protocol":    "agy-voice-v1",
		"sample_rate": 24000,
		"channels":    1,
		"bits":        16,
	})
	client := newVoiceWSClient(conn, s.voiceWS)
	client.enqueue(wsOpText, hello)
	s.voiceWS.add(client)

	disconnectReason := "handler exit"
	defer func() {
		s.voiceWS.removeWithReason(client, disconnectReason)
	}()

	_, pongWait := s.voiceWS.heartbeatTimings()
	refreshReadDeadline := func() {
		_ = conn.SetReadDeadline(time.Now().Add(pongWait))
	}

	for {
		refreshReadDeadline()
		opcode, payload, err := ReadWSFrameWithControl(reader, wsMaxPayloadBytes, func(ctrlOp byte, ctrlPayload []byte) error {
			refreshReadDeadline()
			if ctrlOp == wsOpPing {
				if !client.enqueue(wsOpPong, ctrlPayload) {
					return errWSPongQueueFull
				}
			}
			return nil
		})
		if err != nil {
			disconnectReason = formatWSReadDisconnectReason(err, pongWait)
			return
		}
		refreshReadDeadline()
		switch opcode {
		case wsOpClose:
			disconnectReason = formatWSCloseReason(payload)
			client.enqueue(wsOpClose, nil)
			return
		case wsOpPing:
			if !client.enqueue(wsOpPong, payload) {
				disconnectReason = "send queue full (pong)"
				return
			}
		case wsOpPong:
			// Read deadline already refreshed above.
		case wsOpText:
			var msg wsClientUplinkMsg
			if err := json.Unmarshal(payload, &msg); err != nil {
				continue
			}
			switch strings.ToLower(strings.TrimSpace(msg.Type)) {
			case "abort":
				log.Printf("voice ws: received abort (gen=%d reason=%s playedMs=%d spokenChars=%d hasPartialText=%v)",
					msg.Gen, strings.TrimSpace(msg.Reason), msg.PlayedMs, msg.SpokenChars, strings.TrimSpace(msg.PartialSpokenText) != "")
				s.performBargeInWithReason(msg.Gen, msg.PlayedMs, msg.SpokenChars, msg.PartialSpokenText, msg.Reason)
			case "played_progress":
				s.recordPlayedProgress(msg.Gen, msg.PlayedMs, msg.SpokenChars, msg.PartialSpokenText)
			case "keepalive":
				if s.deps.TTS != nil {
					go func() {
						_ = s.deps.TTS.KeepaliveSTT(s.closeCtx)
					}()
				}
			}
		}
	}
}

func headerContainsToken(headerVal, token string) bool {
	for _, part := range strings.Split(headerVal, ",") {
		if strings.EqualFold(strings.TrimSpace(part), token) {
			return true
		}
	}
	return false
}
