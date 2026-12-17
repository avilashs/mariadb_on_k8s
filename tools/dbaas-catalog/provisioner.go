package main

import "context"

// Provisioner creates and observes the instances of one engine family.
type Provisioner interface {
	// Create starts the work and sets whatever the engine returns (ExternalID). It does not wait.
	Create(ctx context.Context, in *Instance) error
	// Observe brings State and StateReason up to date. A DELETING instance whose removal finished returns done=true.
	Observe(ctx context.Context, in *Instance) (done bool, err error)
	Connection(ctx context.Context, in Instance, reveal bool) (*Connection, error)
	Delete(ctx context.Context, in *Instance) error
}
