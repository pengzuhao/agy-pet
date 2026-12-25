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
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

	wsOpContinuation byte = 0x0
	wsOpText         byte = 0x1
	wsOpBinary       byte = 0x2
	wsOpClose        byte = 0x8
	wsOpPing         byte = 0x9
	wsOpPong         byte = 0xA

	wsMaxPayloadBytes = 2 << 20 // 2 MiB
)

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

// ReadWSFrame reads a complete RFC 6455 message (handling fragmented continuation frames and masking).
func ReadWSFrame(r *bufio.Reader, maxPayload int) (byte, []byte, error) {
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
		if length > uint64(maxPayload) || uint64(len(assembled))+length > uint64(maxPayload) {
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

		// Control frames (ping/pong/close) are never fragmented and may appear inline.
		if opcode >= 0x8 {
			return opcode, payload, nil
		}
		if msgOpcode == 0 {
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

type voiceWSClient struct {
	conn    net.Conn
	writeMu sync.Mutex
	closed  bool
}

func (c *voiceWSClient) sendFrame(opcode byte, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed {
		return net.ErrClosed
	}
	_ = c.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	return WriteWSFrame(c.conn, opcode, payload, false, [4]byte{})
}

func (c *voiceWSClient) close() {
	c.writeMu.Lock()
	if c.closed {
		c.writeMu.Unlock()
		return
	}
	c.closed = true
	_ = c.conn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
	_ = WriteWSFrame(c.conn, wsOpClose, nil, false, [4]byte{})
	_ = c.conn.Close()
	c.writeMu.Unlock()
}

type voiceWSHub struct {
	mu      sync.RWMutex
	clients map[*voiceWSClient]struct{}
}

func newVoiceWSHub() *voiceWSHub {
	return &voiceWSHub{
		clients: make(map[*voiceWSClient]struct{}),
	}
}

func (h *voiceWSHub) add(c *voiceWSClient) {
	h.mu.Lock()
	h.clients[c] = struct{}{}
	h.mu.Unlock()
}

func (h *voiceWSHub) remove(c *voiceWSClient) {
	h.mu.Lock()
	delete(h.clients, c)
	h.mu.Unlock()
	c.close()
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

	var failed []*voiceWSClient
	for _, c := range targets {
		if err := c.sendFrame(opcode, payload); err != nil {
			failed = append(failed, c)
		}
	}
	if len(failed) > 0 {
		h.mu.Lock()
		for _, c := range failed {
			delete(h.clients, c)
		}
		h.mu.Unlock()
		for _, c := range failed {
			c.close()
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
}

type wsClientUplinkMsg struct {
	Type              string `json:"type"` // abort | played_progress | keepalive
	Gen               uint64 `json:"gen,omitempty"`
	PlayedMs          int    `json:"played_ms,omitempty"`
	SpokenChars       int    `json:"spoken_chars,omitempty"`
	PartialSpokenText string `json:"partial_spoken_text,omitempty"`
}

// handleVoiceWS upgrades GET /ws/voice using pure stdlib RFC 6455 WebSocket handshake.
// Downlink: binary 24kHz mono PCM16 frames + JSON control events (stream_tts_start, detail_card, voice_turn_done, degraded, audio_stop).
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

	client := &voiceWSClient{conn: conn}
	s.voiceWS.add(client)
	defer s.voiceWS.remove(client)

	// Send initial handshake hello event so clients know PCM format immediately.
	hello, _ := json.Marshal(map[string]any{
		"type":        "hello",
		"protocol":    "agy-voice-v1",
		"sample_rate": 24000,
		"channels":    1,
		"bits":        16,
	})
	_ = client.sendFrame(wsOpText, hello)

	reader := rw.Reader
	for {
		opcode, payload, err := ReadWSFrame(reader, wsMaxPayloadBytes)
		if err != nil {
			return
		}
		switch opcode {
		case wsOpClose:
			return
		case wsOpPing:
			_ = client.sendFrame(wsOpPong, payload)
		case wsOpPong:
			// ignore
		case wsOpText:
			var msg wsClientUplinkMsg
			if err := json.Unmarshal(payload, &msg); err != nil {
				continue
			}
			switch strings.ToLower(strings.TrimSpace(msg.Type)) {
			case "abort":
				s.performBargeIn(msg.Gen, msg.PlayedMs, msg.SpokenChars, msg.PartialSpokenText)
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
