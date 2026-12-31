package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os/exec"
	"sort"
	"strings"
	"time"
)

type tailscalePeer struct {
	HostName string `json:"host_name"`
	DNSName  string `json:"dns_name"`
	IP       string `json:"ip"`
	OS       string `json:"os"`
	Online   bool   `json:"online"`
	IsSelf   bool   `json:"is_self"`
}

type tailscaleStatus struct {
	Available bool            `json:"available"`
	Note      string          `json:"note,omitempty"`
	Peers     []tailscalePeer `json:"peers"`
}

func parseTailscaleStatus(raw []byte) tailscaleStatus {
	var parsed struct {
		BackendState string `json:"BackendState"`
		Self         *struct {
			HostName     string   `json:"HostName"`
			DNSName      string   `json:"DNSName"`
			TailscaleIPs []string `json:"TailscaleIPs"`
			OS           string   `json:"OS"`
			Online       bool     `json:"Online"`
		} `json:"Self"`
		Peer map[string]struct {
			HostName     string   `json:"HostName"`
			DNSName      string   `json:"DNSName"`
			TailscaleIPs []string `json:"TailscaleIPs"`
			OS           string   `json:"OS"`
			Online       bool     `json:"Online"`
		} `json:"Peer"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return tailscaleStatus{Available: false, Note: "Could not parse Tailscale status.", Peers: []tailscalePeer{}}
	}
	if parsed.BackendState != "Running" {
		note := "Tailscale is not running."
		if parsed.BackendState != "" {
			note = "Tailscale state: " + parsed.BackendState
		}
		return tailscaleStatus{Available: false, Note: note, Peers: []tailscalePeer{}}
	}
	pickIP := func(ips []string) string {
		for _, ip := range ips {
			if strings.Contains(ip, ".") {
				return ip
			}
		}
		if len(ips) > 0 {
			return ips[0]
		}
		return ""
	}
	var peers []tailscalePeer
	if parsed.Self != nil {
		peers = append(peers, tailscalePeer{
			HostName: parsed.Self.HostName,
			DNSName:  strings.TrimSuffix(parsed.Self.DNSName, "."),
			IP:       pickIP(parsed.Self.TailscaleIPs),
			OS:       parsed.Self.OS,
			Online:   parsed.Self.Online,
			IsSelf:   true,
		})
	}
	var remotes []tailscalePeer
	for _, p := range parsed.Peer {
		if p.HostName == "" && p.DNSName == "" {
			continue
		}
		remotes = append(remotes, tailscalePeer{
			HostName: p.HostName,
			DNSName:  strings.TrimSuffix(p.DNSName, "."),
			IP:       pickIP(p.TailscaleIPs),
			OS:       p.OS,
			Online:   p.Online,
		})
	}
	sort.Slice(remotes, func(i, j int) bool {
		if remotes[i].Online != remotes[j].Online {
			return remotes[i].Online
		}
		return strings.ToLower(remotes[i].HostName) < strings.ToLower(remotes[j].HostName)
	})
	peers = append(peers, remotes...)
	return tailscaleStatus{Available: true, Peers: peers}
}

func discoverTailscale(ctx context.Context) tailscaleStatus {
	candidates := []string{
		"tailscale",
		"/Applications/Tailscale.app/Contents/MacOS/Tailscale",
		"/opt/homebrew/bin/tailscale",
		"/usr/local/bin/tailscale",
		"/usr/bin/tailscale",
	}
	exe := ""
	for _, c := range candidates {
		if path, err := exec.LookPath(c); err == nil {
			exe = path
			break
		}
	}
	if exe == "" {
		return tailscaleStatus{
			Available: false,
			Note:      "Tailscale CLI not found. Install Tailscale or add a LAN / WireGuard address manually.",
			Peers:     []tailscalePeer{},
		}
	}
	tctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	cmd := exec.CommandContext(tctx, exe, "status", "--json")
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		return tailscaleStatus{
			Available: false,
			Note:      "Tailscale is installed but not connected.",
			Peers:     []tailscalePeer{},
		}
	}
	return parseTailscaleStatus(out.Bytes())
}
