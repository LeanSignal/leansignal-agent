// Copyright 2026 LeanSignal
// SPDX-License-Identifier: Apache-2.0

// controlstub is a minimal stand-in for lean-api's AgentControl gRPC service,
// used only by scripts/dev/kind-e2e.sh. It is NOT lean-api: it keeps no agent
// registry, no metric index, no dashboards or rules, and accepts exactly one
// (fake) agent key. What it does mirror from lean-api's agent gRPC server:
//   - Connect authenticates the x-agent-key metadata (one fake key accepted),
//   - pushes the current demand set right after connect (only when "ready"),
//   - answers Ping with Pong and re-pushes the demand set when the echoed
//     Ping.demand_hash differs from the current hash,
//   - acks IndexCreate/IndexUpdate/IndexDelete with success (and discards them),
//   - pairs QueryResponse / ConfigSnapshot / CommandResult with pending requests.
//
// An admin HTTP API (in-pod :8090) drives it:
//
//	GET  /state                       connected streams, last hello/ping, counters
//	PUT  /demand        (JSON body)   set + broadcast a demand set ({"metrics":[...],"metric_selectors":[...],
//	                                  "log_selectors":[...],"trace_selectors":[...],"trace_demands":[{"selector","filter_id"}]})
//	                                  hash is recomputed with lean-api's HashDemandList algorithm; a
//	                                  "hash" in the body is only compared and reported (POST works too)
//	DELETE /demand                    back to "not ready" (lean-api before its first FilterSync: pushes nothing)
//	POST /query?target=vm|loki|tempo&path=...&q=<raw query string>   query tunnel round trip
//	GET  /config                      GetConfig -> ConfigSnapshot
//	POST /status                      GetStatus -> CommandResult
//	POST /diagnosis                   GetDiagnosis (fire-and-forget)
//	POST /kick                        end every open stream (agent reconnects)
//
// State is in memory only: a restarted stub is "not ready" until a demand is
// set again (or -demand points at a file).
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"sort"
	"sync"
	"time"

	agentv1 "github.com/leansignal/leansignal-agent/proto/gen/leansignal/agent/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/keepalive"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"
)

type traceDemand struct {
	Selector string `json:"selector"`
	FilterID string `json:"filter_id"`
}

type demand struct {
	Metrics         []string      `json:"metrics"`
	MetricSelectors []string      `json:"metric_selectors"`
	LogSelectors    []string      `json:"log_selectors"`
	TraceSelectors  []string      `json:"trace_selectors"`
	TraceDemands    []traceDemand `json:"trace_demands"`
	Hash            uint64        `json:"hash"`
}

// hashDemandList is a faithful copy of lean-api service.HashDemandList (FNV-1a 64,
// domain-prefixed entries, lists already sorted by the caller).
func hashDemandList(d demand) uint64 {
	h := fnv.New64a()
	w := func(prefix, s string) {
		h.Write([]byte(prefix))
		h.Write([]byte(s))
		h.Write([]byte{'\n'})
	}
	for _, m := range d.Metrics {
		w("metric:", m)
	}
	for _, s := range d.MetricSelectors {
		w("mseries:", s)
	}
	for _, s := range d.LogSelectors {
		w("logs:", s)
	}
	for _, s := range d.TraceSelectors {
		w("traces:", s)
	}
	for _, t := range d.TraceDemands {
		h.Write([]byte("tracedemand:"))
		h.Write([]byte(t.FilterID))
		h.Write([]byte{'='})
		h.Write([]byte(t.Selector))
		h.Write([]byte{'\n'})
	}
	return h.Sum64()
}

func normalize(d *demand) {
	for _, l := range []*[]string{&d.Metrics, &d.MetricSelectors, &d.LogSelectors, &d.TraceSelectors} {
		seen := map[string]struct{}{}
		out := []string{}
		for _, s := range *l {
			if _, ok := seen[s]; !ok {
				seen[s] = struct{}{}
				out = append(out, s)
			}
		}
		sort.Strings(out)
		*l = out
	}
	sort.Slice(d.TraceDemands, func(i, j int) bool {
		if d.TraceDemands[i].FilterID != d.TraceDemands[j].FilterID {
			return d.TraceDemands[i].FilterID < d.TraceDemands[j].FilterID
		}
		return d.TraceDemands[i].Selector < d.TraceDemands[j].Selector
	})
}

type stream struct {
	id      int
	peer    string
	srv     agentv1.AgentControl_ConnectServer
	writeMu sync.Mutex
	done    chan struct{}
	once    sync.Once

	mu        sync.Mutex
	hello     string
	lastPing  *agentv1.Ping
	pingAt    time.Time
	counts    map[string]int
	idxSeries int
	connected time.Time
}

func (s *stream) send(m *agentv1.ServerMessage) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	return s.srv.Send(m)
}

func (s *stream) kick() { s.once.Do(func() { close(s.done) }) }

type server struct {
	agentv1.UnimplementedAgentControlServer
	key string

	mu      sync.Mutex
	seq     int
	streams map[int]*stream
	ready   bool
	cur     demand
	pushes  int

	corrMu  sync.Mutex
	corrSeq uint64
	pending map[uint64]chan *agentv1.AgentMessage
}

func jlog(kv map[string]any) {
	kv["ts"] = time.Now().UTC().Format(time.RFC3339Nano)
	b, _ := json.Marshal(kv)
	fmt.Println(string(b))
}

func (s *server) demandMsg() *agentv1.ServerMessage {
	d := s.cur
	td := make([]*agentv1.TraceDemand, 0, len(d.TraceDemands))
	for _, t := range d.TraceDemands {
		td = append(td, &agentv1.TraceDemand{Selector: t.Selector, FilterId: t.FilterID})
	}
	return &agentv1.ServerMessage{Body: &agentv1.ServerMessage_DemandSet{DemandSet: &agentv1.DemandSet{
		Metrics: d.Metrics, MetricSelectors: d.MetricSelectors, LogSelectors: d.LogSelectors,
		TraceSelectors: d.TraceSelectors, TraceDemands: td, Hash: d.Hash,
	}}}
}

func (s *server) pushDemand(st *stream, why string) {
	s.mu.Lock()
	if !s.ready {
		s.mu.Unlock()
		return
	}
	msg := s.demandMsg()
	h := s.cur.Hash
	s.pushes++
	s.mu.Unlock()
	err := st.send(msg)
	jlog(map[string]any{"ev": "demand_push", "stream": st.id, "why": why, "hash": fmt.Sprint(h), "err": fmt.Sprint(err)})
}

func (s *server) Connect(srv agentv1.AgentControl_ConnectServer) error {
	ctx := srv.Context()
	key := ""
	if md, ok := metadata.FromIncomingContext(ctx); ok {
		if v := md.Get("x-agent-key"); len(v) > 0 {
			key = v[0]
		}
	}
	p := "?"
	if pr, ok := peer.FromContext(ctx); ok {
		p = pr.Addr.String()
	}
	if key == "" {
		jlog(map[string]any{"ev": "auth_reject", "peer": p, "reason": "missing x-agent-key"})
		return status.Error(codes.Unauthenticated, "missing x-agent-key")
	}
	if key != s.key {
		jlog(map[string]any{"ev": "auth_reject", "peer": p, "reason": "invalid agent key"})
		return status.Error(codes.Unauthenticated, "invalid agent key")
	}

	s.mu.Lock()
	s.seq++
	st := &stream{id: s.seq, peer: p, srv: srv, done: make(chan struct{}), counts: map[string]int{}, connected: time.Now()}
	s.streams[st.id] = st
	s.mu.Unlock()
	jlog(map[string]any{"ev": "connected", "stream": st.id, "peer": p})
	defer func() {
		s.mu.Lock()
		delete(s.streams, st.id)
		s.mu.Unlock()
	}()

	s.pushDemand(st, "on_connect")

	type rr struct {
		m   *agentv1.AgentMessage
		err error
	}
	ch := make(chan rr)
	go func() {
		for {
			m, err := srv.Recv()
			select {
			case ch <- rr{m, err}:
				if err != nil {
					return
				}
			case <-st.done:
				return
			}
		}
	}()
	for {
		select {
		case <-st.done:
			jlog(map[string]any{"ev": "kicked", "stream": st.id})
			return status.Error(codes.Unavailable, "kicked by stub admin")
		case r := <-ch:
			if r.err != nil {
				jlog(map[string]any{"ev": "disconnected", "stream": st.id, "err": r.err.Error()})
				return r.err
			}
			s.handle(st, r.m)
		}
	}
}

func (s *server) handle(st *stream, m *agentv1.AgentMessage) {
	ack := func(msg string) {
		_ = st.send(&agentv1.ServerMessage{CorrelationId: m.GetCorrelationId(),
			Body: &agentv1.ServerMessage_Ack{Ack: &agentv1.Ack{Success: true, Message: msg}}})
	}
	st.mu.Lock()
	defer func() { st.mu.Unlock() }()
	switch b := m.GetBody().(type) {
	case *agentv1.AgentMessage_Hello:
		st.counts["hello"]++
		st.hello = b.Hello.GetVersion()
		jlog(map[string]any{"ev": "hello", "stream": st.id, "version": st.hello})
	case *agentv1.AgentMessage_Ping:
		st.counts["ping"]++
		st.lastPing = b.Ping
		st.pingAt = time.Now()
		_ = st.send(&agentv1.ServerMessage{Body: &agentv1.ServerMessage_Pong{Pong: &agentv1.Pong{}}})
		s.mu.Lock()
		ready, cur := s.ready, s.cur.Hash
		s.mu.Unlock()
		jlog(map[string]any{"ev": "ping", "stream": st.id, "known": b.Ping.GetKnownCacheSize(), "discovered": b.Ping.GetDiscoveredCacheSize(),
			"pending_backend_updates": b.Ping.GetPendingBackendUpdates(), "demand": b.Ping.GetDemandCacheSize(),
			"demanded_known": b.Ping.GetDemandedKnownCacheSize(), "demand_hash": fmt.Sprint(b.Ping.GetDemandHash()),
			"demand_last_update": b.Ping.GetDemandLastUpdate(), "server_hash": fmt.Sprint(cur), "ready": ready})
		if ready && b.Ping.GetDemandHash() != cur {
			st.mu.Unlock()
			s.pushDemand(st, "ping_hash_mismatch")
			st.mu.Lock()
		}
	case *agentv1.AgentMessage_IndexCreate:
		st.counts["index_create"]++
		st.idxSeries += len(b.IndexCreate.GetSeries())
		ack("discarded: lean-api keeps no metric index")
	case *agentv1.AgentMessage_IndexUpdate:
		st.counts["index_update"]++
		ack("discarded: lean-api keeps no metric index")
	case *agentv1.AgentMessage_IndexDelete:
		st.counts["index_delete"]++
		ack("discarded: lean-api keeps no metric index")
	case *agentv1.AgentMessage_CommandResult:
		st.counts["command_result"]++
		jlog(map[string]any{"ev": "command_result", "stream": st.id, "corr": m.GetCorrelationId(),
			"success": b.CommandResult.GetSuccess(), "message": b.CommandResult.GetMessage()})
		s.resolve(m)
	case *agentv1.AgentMessage_QueryResponse:
		st.counts["query_response"]++
		s.resolve(m)
	case *agentv1.AgentMessage_ConfigSnapshot:
		st.counts["config_snapshot"]++
		s.resolve(m)
	default:
		st.counts["unknown"]++
	}
}

func (s *server) resolve(m *agentv1.AgentMessage) {
	id := m.GetCorrelationId()
	if id == 0 {
		return
	}
	s.corrMu.Lock()
	ch, ok := s.pending[id]
	delete(s.pending, id)
	s.corrMu.Unlock()
	if ok {
		ch <- m
	}
}

// one returns the single connected stream (newest), as lean-api keys streams per agent.
func (s *server) one() (*stream, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var best *stream
	for _, st := range s.streams {
		if best == nil || st.id > best.id {
			best = st
		}
	}
	if best == nil {
		return nil, errors.New("agent not connected")
	}
	return best, nil
}

func (s *server) sendAndWait(ctx context.Context, build func(id uint64) *agentv1.ServerMessage) (*agentv1.AgentMessage, error) {
	st, err := s.one()
	if err != nil {
		return nil, err
	}
	s.corrMu.Lock()
	s.corrSeq++
	id := s.corrSeq
	ch := make(chan *agentv1.AgentMessage, 1)
	s.pending[id] = ch
	s.corrMu.Unlock()
	defer func() { s.corrMu.Lock(); delete(s.pending, id); s.corrMu.Unlock() }()
	if err := st.send(build(id)); err != nil {
		return nil, err
	}
	select {
	case r := <-ch:
		return r, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
}

func (s *server) admin() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/state", func(w http.ResponseWriter, _ *http.Request) {
		s.mu.Lock()
		out := map[string]any{"ready": s.ready, "hash": fmt.Sprint(s.cur.Hash), "pushes": s.pushes, "demand": s.cur}
		var sts []map[string]any
		for _, st := range s.streams {
			st.mu.Lock()
			e := map[string]any{"stream": st.id, "peer": st.peer, "hello": st.hello, "counts": st.counts,
				"index_series_reported": st.idxSeries, "connected": st.connected.UTC().Format(time.RFC3339)}
			if st.lastPing != nil {
				e["last_ping"] = map[string]any{"at": st.pingAt.UTC().Format(time.RFC3339), "known": st.lastPing.GetKnownCacheSize(),
					"demanded_known": st.lastPing.GetDemandedKnownCacheSize(), "demand_hash": fmt.Sprint(st.lastPing.GetDemandHash()),
					"discovered": st.lastPing.GetDiscoveredCacheSize(), "demand": st.lastPing.GetDemandCacheSize()}
			}
			st.mu.Unlock()
			sts = append(sts, e)
		}
		s.mu.Unlock()
		out["streams"] = sts
		writeJSON(w, 200, out)
	})
	mux.HandleFunc("/demand", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodPut, http.MethodPost:
			var d demand
			if err := json.NewDecoder(r.Body).Decode(&d); err != nil {
				writeJSON(w, 400, map[string]any{"error": err.Error()})
				return
			}
			given := d.Hash
			normalize(&d)
			d.Hash = hashDemandList(d)
			s.mu.Lock()
			s.cur, s.ready = d, true
			var sts []*stream
			for _, st := range s.streams {
				sts = append(sts, st)
			}
			s.mu.Unlock()
			jlog(map[string]any{"ev": "demand_set", "hash": fmt.Sprint(d.Hash), "given_hash": fmt.Sprint(given),
				"hash_matches_given": given == 0 || given == d.Hash, "metric_selectors": len(d.MetricSelectors),
				"metrics": len(d.Metrics), "logs": len(d.LogSelectors), "traces": len(d.TraceSelectors)})
			// ?broadcast=0 sets the demand without pushing it (a missed broadcast):
			// the agent then only gets it through the ping hash-mismatch re-push.
			if r.URL.Query().Get("broadcast") != "0" {
				for _, st := range sts {
					s.pushDemand(st, "broadcast")
				}
			}
			writeJSON(w, 200, map[string]any{"hash": fmt.Sprint(d.Hash), "given_hash": fmt.Sprint(given), "streams": len(sts)})
		case http.MethodDelete:
			s.mu.Lock()
			s.ready, s.cur = false, demand{}
			s.mu.Unlock()
			jlog(map[string]any{"ev": "demand_unready"})
			writeJSON(w, 200, map[string]any{"ready": false})
		default:
			http.Error(w, "method", 405)
		}
	})
	mux.HandleFunc("/query", func(w http.ResponseWriter, r *http.Request) {
		tgt := agentv1.QueryTarget_QUERY_TARGET_VM
		switch r.URL.Query().Get("target") {
		case "loki":
			tgt = agentv1.QueryTarget_QUERY_TARGET_LOKI
		case "tempo":
			tgt = agentv1.QueryTarget_QUERY_TARGET_TEMPO
		}
		method := r.URL.Query().Get("method")
		if method == "" {
			method = "GET"
		}
		body, _ := io.ReadAll(r.Body)
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		t0 := time.Now()
		rep, err := s.sendAndWait(ctx, func(id uint64) *agentv1.ServerMessage {
			return &agentv1.ServerMessage{CorrelationId: id, Body: &agentv1.ServerMessage_QueryRequest{QueryRequest: &agentv1.QueryRequest{
				Method: method, Path: r.URL.Query().Get("path"), RawQuery: r.URL.Query().Get("q"), Body: body, Target: tgt,
				Headers: fwdHeaders(r),
			}}}
		})
		if err != nil {
			writeJSON(w, 503, map[string]any{"error": err.Error()})
			return
		}
		qr := rep.GetQueryResponse()
		jlog(map[string]any{"ev": "query", "target": tgt.String(), "path": r.URL.Query().Get("path"), "status": qr.GetStatusCode(),
			"bytes": len(qr.GetBody()), "agent_error": qr.GetError(), "ms": time.Since(t0).Milliseconds()})
		w.Header().Set("X-Agent-Status", fmt.Sprint(qr.GetStatusCode()))
		w.Header().Set("X-Agent-Error", qr.GetError())
		for _, h := range qr.GetHeaders() {
			for _, v := range h.GetValues() {
				w.Header().Add("X-Agent-H-"+h.GetName(), v)
			}
		}
		w.WriteHeader(200)
		_, _ = w.Write(qr.GetBody())
	})
	mux.HandleFunc("/config", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
		defer cancel()
		rep, err := s.sendAndWait(ctx, func(id uint64) *agentv1.ServerMessage {
			return &agentv1.ServerMessage{CorrelationId: id, Body: &agentv1.ServerMessage_GetConfig{GetConfig: &agentv1.GetConfig{}}}
		})
		if err != nil {
			writeJSON(w, 503, map[string]any{"error": err.Error()})
			return
		}
		snap := rep.GetConfigSnapshot()
		var files []map[string]any
		for _, f := range snap.GetFiles() {
			files = append(files, map[string]any{"path": f.GetPath(), "bytes": len(f.GetContent()), "writable": f.GetWritable(),
				"error": f.GetError(), "head": string(f.GetContent()[:min(200, len(f.GetContent()))])})
		}
		writeJSON(w, 200, map[string]any{"primary_path": snap.GetPrimaryPath(), "write_enabled": snap.GetWriteEnabled(), "error": snap.GetError(), "files": files})
	})
	mux.HandleFunc("/status", func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
		defer cancel()
		rep, err := s.sendAndWait(ctx, func(id uint64) *agentv1.ServerMessage {
			return &agentv1.ServerMessage{CorrelationId: id, Body: &agentv1.ServerMessage_GetStatus{GetStatus: &agentv1.GetStatus{}}}
		})
		if err != nil {
			writeJSON(w, 503, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, 200, map[string]any{"success": rep.GetCommandResult().GetSuccess(), "message": rep.GetCommandResult().GetMessage()})
	})
	mux.HandleFunc("/diagnosis", func(w http.ResponseWriter, _ *http.Request) {
		st, err := s.one()
		if err != nil {
			writeJSON(w, 503, map[string]any{"error": err.Error()})
			return
		}
		err = st.send(&agentv1.ServerMessage{Body: &agentv1.ServerMessage_GetDiagnosis{GetDiagnosis: &agentv1.GetDiagnosis{}}})
		writeJSON(w, 200, map[string]any{"sent": err == nil})
	})
	mux.HandleFunc("/kick", func(w http.ResponseWriter, _ *http.Request) {
		s.mu.Lock()
		n := 0
		for _, st := range s.streams {
			st.kick()
			n++
		}
		s.mu.Unlock()
		writeJSON(w, 200, map[string]any{"kicked": n})
	})
	return mux
}

func main() {
	grpcAddr := flag.String("grpc", ":9090", "plaintext h2c gRPC listen address")
	adminAddr := flag.String("admin", ":8090", "admin HTTP listen address")
	key := flag.String("key", "ls-e2e-FAKE-agent-key-0000000000000000", "the one accepted x-agent-key")
	demandFile := flag.String("demand", "", "optional JSON demand set file: start ready with it")
	flag.Parse()
	log.SetFlags(0)

	s := &server{key: *key, streams: map[int]*stream{}, pending: map[uint64]chan *agentv1.AgentMessage{}}
	if *demandFile != "" {
		b, err := os.ReadFile(*demandFile)
		if err != nil {
			log.Fatal(err)
		}
		var d demand
		if err := json.Unmarshal(b, &d); err != nil {
			log.Fatalf("%s: %v", *demandFile, err)
		}
		normalize(&d)
		d.Hash = hashDemandList(d)
		s.cur, s.ready = d, true
		jlog(map[string]any{"ev": "demand_set", "hash": fmt.Sprint(d.Hash), "from": *demandFile})
	}
	lis, err := net.Listen("tcp", *grpcAddr)
	if err != nil {
		log.Fatal(err)
	}
	// Same options as lean-api cmd/server/main.go (2cdcaba).
	gs := grpc.NewServer(
		grpc.MaxRecvMsgSize(16<<20), grpc.MaxSendMsgSize(16<<20),
		grpc.KeepaliveParams(keepalive.ServerParameters{Time: 30 * time.Second, Timeout: 20 * time.Second}),
		grpc.KeepaliveEnforcementPolicy(keepalive.EnforcementPolicy{MinTime: 10 * time.Second, PermitWithoutStream: true}),
	)
	agentv1.RegisterAgentControlServer(gs, s)
	go func() { log.Fatal(http.ListenAndServe(*adminAddr, s.admin())) }()
	jlog(map[string]any{"ev": "listening", "grpc": *grpcAddr, "admin": *adminAddr})
	log.Fatal(gs.Serve(lis))
}

// fwdHeaders forwards Content-Type/Accept like lean-api's tunnel proxy does.
func fwdHeaders(r *http.Request) []*agentv1.Header {
	hs := []*agentv1.Header{{Name: "Accept", Values: []string{"application/json"}}}
	if ct := r.Header.Get("Content-Type"); ct != "" {
		hs = append(hs, &agentv1.Header{Name: "Content-Type", Values: []string{ct}})
	}
	return hs
}
