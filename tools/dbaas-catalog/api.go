package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strings"
	"time"
)

// Server is the catalog's HTTP API. Every call is made with a project's bearer token and only reaches that project.
type Server struct {
	Store          Store
	Provisioners   map[string]Provisioner // by engine
	Tokens         map[string]string      // project -> token
	ObserveEnabled bool
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /v1/engines", s.engines)
	mux.HandleFunc("POST /v1/projects/{project}/instances", s.auth(s.create))
	mux.HandleFunc("GET /v1/projects/{project}/instances", s.auth(s.list))
	mux.HandleFunc("GET /v1/projects/{project}/instances/{name}", s.auth(s.get))
	mux.HandleFunc("GET /v1/projects/{project}/instances/{name}/connection", s.auth(s.connection))
	mux.HandleFunc("DELETE /v1/projects/{project}/instances/{name}", s.auth(s.remove))
	return mux
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]any{"error": map[string]any{"code": code, "message": msg}})
}

func (s *Server) auth(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		project := r.PathValue("project")
		got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		want, ok := s.Tokens[project]
		if !ok || got == "" || subtle.ConstantTimeCompare([]byte(got), []byte(want)) != 1 {
			writeErr(w, http.StatusUnauthorized, "missing or wrong token for this project")
			return
		}
		h(w, r)
	}
}

func (s *Server) engines(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, 200, map[string]any{"engines": []map[string]any{
		{"engine": EngineMariaDB, "sizes": []string{"small", "medium", "large"}, "options": []string{"diagnose", "optimizer", "observe"}},
		{"engine": EnginePostgres, "sizes": []string{"small", "medium", "large"}, "options": []string{"diagnose", "optimizer", "observe"}},
		{"engine": EngineClickHouse, "sizes": "see the ClickHouse service's own size list", "options": []string{"diagnose", "observe"}},
	}})
}

func (s *Server) create(w http.ResponseWriter, r *http.Request) {
	var req CreateRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeErr(w, 400, "bad request body: "+err.Error())
		return
	}
	if err := req.Validate(s.ObserveEnabled); err != nil {
		writeErr(w, 422, err.Error())
		return
	}
	p, ok := s.Provisioners[req.Engine]
	if !ok {
		writeErr(w, 422, "engine "+req.Engine+" is not available in this catalog")
		return
	}
	in := Instance{
		Project: r.PathValue("project"), Name: req.Name, Engine: req.Engine, Size: req.Size,
		Databases: req.Databases, Options: req.Options, State: StateProvisioning, StateReason: "accepted",
	}
	if req.Replicas != nil {
		in.Replicas = *req.Replicas
	}
	if req.Engine == EngineClickHouse {
		c := req
		in.CH = &c
	}
	if err := s.Store.Create(r.Context(), in); err != nil {
		if errors.Is(err, ErrExists) {
			writeErr(w, 409, err.Error())
			return
		}
		writeErr(w, 500, err.Error())
		return
	}
	if err := p.Create(r.Context(), &in); err != nil {
		in.State, in.StateReason = StateFailed, "could not start: "+err.Error()
		_ = s.Store.Put(r.Context(), in)
		writeErr(w, 502, err.Error())
		return
	}
	_ = s.Store.Put(r.Context(), in)
	writeJSON(w, 202, in)
}

func (s *Server) lookup(w http.ResponseWriter, r *http.Request) (Instance, bool) {
	in, err := s.Store.Get(r.Context(), r.PathValue("name"))
	if err != nil || in.Project != r.PathValue("project") {
		// An instance of another project is reported as absent, so names do not leak across projects.
		writeErr(w, 404, "instance not found")
		return Instance{}, false
	}
	return in, true
}

func (s *Server) list(w http.ResponseWriter, r *http.Request) {
	l, err := s.Store.List(r.Context(), r.PathValue("project"))
	if err != nil {
		writeErr(w, 500, err.Error())
		return
	}
	writeJSON(w, 200, map[string]any{"instances": l})
}

func (s *Server) get(w http.ResponseWriter, r *http.Request) {
	if in, ok := s.lookup(w, r); ok {
		writeJSON(w, 200, in)
	}
}

func (s *Server) connection(w http.ResponseWriter, r *http.Request) {
	in, ok := s.lookup(w, r)
	if !ok {
		return
	}
	if in.State != StateActive {
		writeErr(w, 409, "the instance is "+in.State+", not ACTIVE")
		return
	}
	c, err := s.Provisioners[in.Engine].Connection(r.Context(), in, r.URL.Query().Get("reveal") == "true")
	if err != nil {
		writeErr(w, 502, err.Error())
		return
	}
	writeJSON(w, 200, c)
}

func (s *Server) remove(w http.ResponseWriter, r *http.Request) {
	in, ok := s.lookup(w, r)
	if !ok {
		return
	}
	if in.State == StateDeleting {
		writeJSON(w, 202, in)
		return
	}
	if err := s.Provisioners[in.Engine].Delete(r.Context(), &in); err != nil {
		writeErr(w, 502, err.Error())
		return
	}
	_ = s.Store.Put(r.Context(), in)
	writeJSON(w, 202, in)
}

// Reconcile brings every record up to date with its engine, and removes the records of finished deletions.
func (s *Server) Reconcile(ctx context.Context) {
	l, err := s.Store.List(ctx, "")
	if err != nil {
		log.Printf("reconcile: list: %v", err)
		return
	}
	for _, in := range l {
		p, ok := s.Provisioners[in.Engine]
		if !ok {
			continue
		}
		before := in
		done, err := p.Observe(ctx, &in)
		switch {
		case err != nil:
			log.Printf("reconcile %s: %v", in.Name, err)
		case done:
			if err := s.Store.Delete(ctx, in.Name); err != nil {
				log.Printf("reconcile %s: delete record: %v", in.Name, err)
			}
		case in.State != before.State || in.StateReason != before.StateReason:
			_ = s.Store.Put(ctx, in)
		}
	}
}

func (s *Server) RunReconciler(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.Reconcile(ctx)
		}
	}
}
