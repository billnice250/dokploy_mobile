package main

import (
	"slices"
	"strings"
)

var allowedCriticalEvents = []string{
	"deployment_failure",
	"database_backup_failure",
	"volume_backup_failure",
	"dokploy_backup_failure",
	"server_cpu_threshold",
	"server_memory_threshold",
}

// Policy is a strict, opt-in allowlist; omission on create means ordinary delivery.
// Return a non-nil empty slice so the JSON contract is [] rather than null.
func normalizeCriticalEvents(events []string) ([]string, bool) {
	if len(events) > len(allowedCriticalEvents) {
		return nil, false
	}
	out := make([]string, 0, len(events))
	for _, event := range events {
		if !slices.Contains(allowedCriticalEvents, event) || slices.Contains(out, event) {
			return nil, false
		}
		out = append(out, event)
	}
	return out, true
}

func criticalEvent(typ, status, alertType string) string {
	// The fields have been normalized independently from titles/bodies; status
	// success, arbitrary priorities and unknown event types can never trigger urgency.
	if alertType == "server-threshold" && status == "alert" {
		switch typ {
		case "cpu":
			return "server_cpu_threshold"
		case "memory":
			return "server_memory_threshold"
		}
	}
	if alertType != "" || (status != "error" && status != "failed") {
		return ""
	}
	switch typ {
	case "build":
		return "deployment_failure"
	case "database-backup":
		return "database_backup_failure"
	case "volume-backup":
		return "volume_backup_failure"
	case "dokploy-backup":
		return "dokploy_backup_failure"
	}
	return ""
}

func normalizedField(v string, allowed ...string) string {
	v = strings.ToLower(strings.TrimSpace(v))
	if slices.Contains(allowed, v) {
		return v
	}
	return ""
}

func normalizeEvent(n *notification) {
	if n.AlertType != "" && normalizedField(n.AlertType, "server-threshold") == "" {
		n.AlertType = "other"
	} else {
		n.AlertType = normalizedField(n.AlertType, "server-threshold")
	}
	n.Type = normalizedField(n.Type, "build", "database-backup", "volume-backup", "dokploy-backup", "backup", "docker-cleanup", "dokploy-restart", "server-threshold", "cpu", "memory", "test", "other")
	if n.Type == "" {
		n.Type = "other"
	}
	n.Status = normalizedField(n.Status, "success", "error", "failed", "pending", "running", "alert")
}
