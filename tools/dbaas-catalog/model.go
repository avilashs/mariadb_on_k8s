package main

import (
	"fmt"
	"regexp"
	"time"
)

// Instance states, the same words for every engine.
const (
	StateProvisioning = "PROVISIONING"
	StateActive       = "ACTIVE"
	StateFailed       = "FAILED"
	StateDeleting     = "DELETING"
)

const (
	EngineMariaDB    = "mariadb"
	EnginePostgres   = "postgres"
	EngineClickHouse = "clickhouse"
)

var (
	nameRe  = regexp.MustCompile(`^[a-z][a-z0-9-]{1,26}[a-z0-9]$`)
	identRe = regexp.MustCompile(`^[a-z][a-z0-9_]{0,30}$`)
)

// Options attach the platform's add-ons to an instance.
type Options struct {
	// Diagnose: the on-call triage agent reads this instance and triages its critical alerts.
	Diagnose bool `json:"diagnose,omitempty"`
	// Optimizer: the AI query optimizer reports slow queries of the instance's first database (notify-only).
	Optimizer bool `json:"optimizer,omitempty"`
	// Observe: logs, metrics and traces of the instance go to ClickLens.
	Observe bool `json:"observe,omitempty"`
}

// Database is a database and the role that owns it (MariaDB and PostgreSQL).
type Database struct {
	Name  string `json:"name"`
	Owner string `json:"owner"`
}

// CreateRequest is the body of POST /v1/projects/{project}/instances.
type CreateRequest struct {
	Name      string     `json:"name"`
	Engine    string     `json:"engine"`
	Size      string     `json:"size"`
	Replicas  *int       `json:"replicas,omitempty"`
	Databases []Database `json:"databases,omitempty"`
	Options   Options    `json:"options"`
	// ClickHouse only, passed to Basalt as they are.
	Tier             string `json:"tier,omitempty"`
	Version          string `json:"version,omitempty"`
	Shards           int    `json:"shards,omitempty"`
	ReplicasPerShard int    `json:"replicasPerShard,omitempty"`
	StorageGiB       int    `json:"storageGiB,omitempty"`
}

// Instance is the catalog's record of one database service.
type Instance struct {
	Project     string     `json:"project"`
	Name        string     `json:"name"`
	Engine      string     `json:"engine"`
	Size        string     `json:"size"`
	Replicas    int        `json:"replicas,omitempty"`
	Databases   []Database `json:"databases,omitempty"`
	Options     Options    `json:"options"`
	State       string     `json:"state"`
	StateReason string     `json:"stateReason,omitempty"`
	ExternalID  string     `json:"externalId,omitempty"` // the engine's own id (Basalt cluster id)
	CreatedAt   time.Time  `json:"createdAt"`
	UpdatedAt   time.Time  `json:"updatedAt"`
	// ClickHouse request fields kept so a retry or a describe shows what was asked.
	CH *CreateRequest `json:"clickhouse,omitempty"`
}

// SecretRef names a Kubernetes Secret key that holds a credential (inside the cluster).
type SecretRef struct {
	Namespace string `json:"namespace"`
	Name      string `json:"name"`
	Key       string `json:"key"`
}

// UserConn is a database user and where its password is.
type UserConn struct {
	Name           string     `json:"name"`
	PasswordSecret *SecretRef `json:"passwordSecret,omitempty"`
	Password       string     `json:"password,omitempty"` // only with ?reveal=true
}

// Connection is what a client needs to connect.
type Connection struct {
	Host          string     `json:"host"`
	Port          int        `json:"port"`
	HTTPSPort     int        `json:"httpsPort,omitempty"`
	TLS           bool       `json:"tls"`
	CACertificate string     `json:"caCertificate,omitempty"`
	CASecret      *SecretRef `json:"caSecret,omitempty"`
	Users         []UserConn `json:"users"`
}

// Validate checks a create request and fills the defaults. platformSizes are the sizes of MariaDB and PostgreSQL.
func (r *CreateRequest) Validate(observeEnabled bool) error {
	if !nameRe.MatchString(r.Name) {
		return fmt.Errorf("name must match %s", nameRe)
	}
	switch r.Engine {
	case EngineMariaDB, EnginePostgres:
		switch r.Size {
		case "":
			r.Size = "small"
		case "small", "medium", "large":
		default:
			return fmt.Errorf("size must be small, medium or large for %s", r.Engine)
		}
		if r.Replicas == nil {
			two := 2
			r.Replicas = &two
		}
		if *r.Replicas < 1 || *r.Replicas > 4 {
			return fmt.Errorf("replicas must be 1 to 4")
		}
		if len(r.Databases) == 0 {
			r.Databases = []Database{{Name: "app", Owner: "app_owner"}}
		}
		for _, d := range r.Databases {
			if !identRe.MatchString(d.Name) || !identRe.MatchString(d.Owner) {
				return fmt.Errorf("database and owner names must match %s", identRe)
			}
			if d.Name == "dbaas_canary" || d.Owner == "canary" {
				return fmt.Errorf("%q and %q are reserved by the platform", "dbaas_canary", "canary")
			}
		}
	case EngineClickHouse:
		if r.Size == "" {
			return fmt.Errorf("size is required for clickhouse (see Basalt's GET /v1/sizes)")
		}
		if r.Options.Optimizer {
			return fmt.Errorf("the query optimizer does not support clickhouse yet")
		}
	default:
		return fmt.Errorf("engine must be mariadb, postgres or clickhouse")
	}
	if r.Options.Observe && !observeEnabled {
		return fmt.Errorf("options.observe: ClickLens is not installed in this catalog")
	}
	return nil
}
