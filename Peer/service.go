package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

func xmlEscape(s string) string {
	r := strings.NewReplacer(
		"&", "&amp;",
		"<", "&lt;",
		">", "&gt;",
		`"`, "&quot;",
	)
	return r.Replace(s)
}

func renderLaunchdPlist(binPath, dataDir, listen, snapDir string) string {
	var args []string
	args = append(args, fmt.Sprintf("    <string>%s</string>", xmlEscape(binPath)))
	if dataDir != "" {
		args = append(args, "    <string>--data-dir</string>")
		args = append(args, fmt.Sprintf("    <string>%s</string>", xmlEscape(dataDir)))
	}
	args = append(args, "    <string>serve</string>")
	args = append(args, "    <string>--listen</string>")
	args = append(args, fmt.Sprintf("    <string>%s</string>", xmlEscape(listen)))
	if snapDir != "" {
		args = append(args, "    <string>--snapshot-dir</string>")
		args = append(args, fmt.Sprintf("    <string>%s</string>", xmlEscape(snapDir)))
	}
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>local.disklens.peer</string>
  <key>ProgramArguments</key>
  <array>
%s
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
`, strings.Join(args, "\n"))
}

func renderSystemdUnit(binPath, dataDir, listen, snapDir string) string {
	quote := func(s string) string {
		if strings.ContainsAny(s, " \t\"") {
			return `"` + strings.ReplaceAll(s, `"`, `\"`) + `"`
		}
		return s
	}
	var parts []string
	parts = append(parts, quote(binPath))
	if dataDir != "" {
		parts = append(parts, "--data-dir", quote(dataDir))
	}
	parts = append(parts, "serve", "--listen", quote(listen))
	if snapDir != "" {
		parts = append(parts, "--snapshot-dir", quote(snapDir))
	}
	return fmt.Sprintf(`[Unit]
Description=DiskLens Peer (Read-Only mTLS)
After=network-online.target tailscaled.service

[Service]
Type=simple
ExecStart=%s
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
`, strings.Join(parts, " "))
}

func serviceTemplatePath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	switch runtime.GOOS {
	case "darwin":
		return filepath.Join(home, "Library", "LaunchAgents", "local.disklens.peer.plist"), nil
	case "linux":
		return filepath.Join(home, ".config", "systemd", "user", "disklens-peer.service"), nil
	default:
		return "", fmt.Errorf("automatic service template installation is supported on macOS and Linux (use Task Scheduler on Windows)")
	}
}
