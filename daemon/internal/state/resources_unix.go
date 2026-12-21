//go:build !windows

package state

import "context"

func collectPlatformHostMetrics(_ context.Context, _ *ResourceUsageSnapshot) bool {
	return false
}
