package sse

import (
	"testing"
	"time"
)

func TestHubBroadcastAndUnsubscribe(t *testing.T) {
	hub := NewHub()
	defer hub.Close()

	ch, unsub := hub.Subscribe()
	if hub.ClientCount() != 1 {
		t.Fatalf("expected 1 client, got %d", hub.ClientCount())
	}

	hub.Broadcast("bubble", map[string]string{"text": "喵~"})

	select {
	case ev := <-ch:
		if ev.Type != "bubble" {
			t.Fatalf("expected event type bubble, got %q", ev.Type)
		}
		if string(ev.Data) != `{"text":"喵~"}` {
			t.Fatalf("unexpected data: %s", ev.Data)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for SSE event")
	}

	unsub()
	if hub.ClientCount() != 0 {
		t.Fatalf("expected 0 clients after unsub, got %d", hub.ClientCount())
	}
}
