package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"
)

// BasaltProvisioner creates ClickHouse clusters through Basalt's tenant API (avilashs/clickhouse_as_service). Basalt
// authenticates by project: one token per project.
type BasaltProvisioner struct {
	BaseURL string
	Tokens  map[string]string // project -> Basalt tenant token
	HTTP    *http.Client
}

func NewBasaltProvisioner(base string, tokens map[string]string) *BasaltProvisioner {
	return &BasaltProvisioner{BaseURL: base, Tokens: tokens, HTTP: &http.Client{Timeout: 30 * time.Second}}
}

type basaltCluster struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	State       string `json:"state"`
	StateReason string `json:"stateReason"`
	Endpoint    struct {
		Host          string `json:"host"`
		NativeTLSPort int    `json:"nativeTlsPort"`
		HTTPSPort     int    `json:"httpsPort"`
		CACertificate string `json:"caCertificate"`
	} `json:"endpoint"`
}

func (b *BasaltProvisioner) do(ctx context.Context, project, method, path string, body any, out any) error {
	tok, ok := b.Tokens[project]
	if !ok {
		return fmt.Errorf("no Basalt token for project %q", project)
	}
	var rd io.Reader
	if body != nil {
		buf, _ := json.Marshal(body)
		rd = bytes.NewReader(buf)
	}
	req, err := http.NewRequestWithContext(ctx, method, b.BaseURL+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if method == http.MethodPost {
		k := make([]byte, 12)
		_, _ = rand.Read(k)
		req.Header.Set("Idempotency-Key", hex.EncodeToString(k))
	}
	resp, err := b.HTTP.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode >= 300 {
		return fmt.Errorf("basalt %s %s: %d %s", method, path, resp.StatusCode, bytes.TrimSpace(data))
	}
	if out != nil {
		return json.Unmarshal(data, out)
	}
	return nil
}

func (b *BasaltProvisioner) Create(ctx context.Context, in *Instance) error {
	req := map[string]any{"name": in.Name, "size": in.Size}
	if c := in.CH; c != nil {
		if c.Tier != "" {
			req["tier"] = c.Tier
		}
		if c.Version != "" {
			req["version"] = c.Version
		}
		if c.Shards > 0 {
			req["shards"] = c.Shards
		}
		if c.ReplicasPerShard > 0 {
			req["replicasPerShard"] = c.ReplicasPerShard
		}
		if c.StorageGiB > 0 {
			req["storageGiB"] = c.StorageGiB
		}
	}
	// Basalt answers 202 with an Operation: its id is the operation's, the cluster's is clusterId.
	var op struct {
		ID        string `json:"id"`
		ClusterID string `json:"clusterId"`
	}
	if err := b.do(ctx, in.Project, http.MethodPost, "/v1/projects/"+in.Project+"/clusters", req, &op); err != nil {
		return err
	}
	if op.ClusterID == "" {
		return fmt.Errorf("basalt did not return the cluster id (operation %s)", op.ID)
	}
	in.ExternalID = op.ClusterID
	return nil
}

func (b *BasaltProvisioner) cluster(ctx context.Context, in Instance) (*basaltCluster, error) {
	var cl basaltCluster
	if err := b.do(ctx, in.Project, http.MethodGet, "/v1/projects/"+in.Project+"/clusters/"+in.ExternalID, nil, &cl); err != nil {
		return nil, err
	}
	return &cl, nil
}

func (b *BasaltProvisioner) Observe(ctx context.Context, in *Instance) (bool, error) {
	cl, err := b.cluster(ctx, *in)
	if err != nil {
		return false, err
	}
	switch cl.State {
	case "ACTIVE", "UPDATING", "DEGRADED":
		in.State, in.StateReason = StateActive, ""
		if cl.State == "DEGRADED" {
			in.StateReason = "degraded: " + cl.StateReason
		}
	case "CREATING":
		in.State, in.StateReason = StateProvisioning, cl.StateReason
	case "FAILED":
		in.State, in.StateReason = StateFailed, cl.StateReason
	case "DELETING":
		in.State, in.StateReason = StateDeleting, cl.StateReason
	case "DELETED":
		return true, nil
	}
	return false, nil
}

func (b *BasaltProvisioner) Delete(ctx context.Context, in *Instance) error {
	if err := b.do(ctx, in.Project, http.MethodDelete, "/v1/projects/"+in.Project+"/clusters/"+in.ExternalID, nil, nil); err != nil {
		return err
	}
	in.State, in.StateReason = StateDeleting, "removing"
	return nil
}

func (b *BasaltProvisioner) Connection(ctx context.Context, in Instance, reveal bool) (*Connection, error) {
	cl, err := b.cluster(ctx, in)
	if err != nil {
		return nil, err
	}
	if cl.Endpoint.Host == "" {
		return nil, fmt.Errorf("the cluster has no endpoint yet (state %s)", cl.State)
	}
	c := &Connection{Host: cl.Endpoint.Host, Port: cl.Endpoint.NativeTLSPort, HTTPSPort: cl.Endpoint.HTTPSPort, TLS: true, CACertificate: cl.Endpoint.CACertificate}
	u := UserConn{Name: "admin"}
	if reveal {
		var cr struct {
			Username string `json:"username"`
			Password string `json:"password"`
		}
		if err := b.do(ctx, in.Project, http.MethodGet, "/v1/projects/"+in.Project+"/clusters/"+in.ExternalID+"/initialCredentials", nil, &cr); err == nil {
			if cr.Username != "" {
				u.Name = cr.Username
			}
			u.Password = cr.Password
		}
	}
	c.Users = []UserConn{u}
	return c, nil
}
