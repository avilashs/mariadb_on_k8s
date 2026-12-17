package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	dynfake "k8s.io/client-go/dynamic/fake"
	kubefake "k8s.io/client-go/kubernetes/fake"
)

type harness struct {
	t    *testing.T
	kube *kubefake.Clientset
	dyn  *dynfake.FakeDynamicClient
	srv  *Server
	ts   *httptest.Server
}

func newHarness(t *testing.T, observe bool) *harness {
	t.Helper()
	kube := kubefake.NewSimpleClientset()
	scheme := runtime.NewScheme()
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(scheme, map[schema.GroupVersionResource]string{gvrMariaDB: "MariaDBList", gvrCNPG: "ClusterList"})
	plat := NewPlatformProvisioner(kube, dyn, PlatformConfig{Namespace: "dbaas-catalog", InstallerImage: "inst:dev", InstallerSA: "dbaas-installer", Env: "aks-rehearsal", NodeClass: "aks-pv2"})
	srv := &Server{
		Store:          NewConfigMapStore(kube, "dbaas-catalog"),
		Provisioners:   map[string]Provisioner{EngineMariaDB: plat, EnginePostgres: plat},
		Tokens:         map[string]string{"demo": "tok-demo", "rival": "tok-rival"},
		ObserveEnabled: observe,
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return &harness{t: t, kube: kube, dyn: dyn, srv: srv, ts: ts}
}

func (h *harness) call(method, path, token string, body any) (int, []byte) {
	h.t.Helper()
	var rd *bytes.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	} else {
		rd = bytes.NewReader(nil)
	}
	req, _ := http.NewRequest(method, h.ts.URL+path, rd)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Fatal(err)
	}
	defer resp.Body.Close()
	var buf bytes.Buffer
	_, _ = buf.ReadFrom(resp.Body)
	return resp.StatusCode, buf.Bytes()
}

func (h *harness) jobs() []batchv1.Job {
	l, _ := h.kube.BatchV1().Jobs("dbaas-catalog").List(context.Background(), metav1.ListOptions{})
	return l.Items
}

func TestValidationDefaultsAndRejections(t *testing.T) {
	ok := CreateRequest{Name: "orders", Engine: EngineMariaDB}
	if err := ok.Validate(false); err != nil {
		t.Fatal(err)
	}
	if ok.Size != "small" || *ok.Replicas != 2 || len(ok.Databases) != 1 {
		t.Fatalf("defaults not applied: %+v", ok)
	}
	for name, r := range map[string]CreateRequest{
		"bad name":          {Name: "Orders!", Engine: EngineMariaDB},
		"bad engine":        {Name: "orders", Engine: "oracle"},
		"bad size":          {Name: "orders", Engine: EnginePostgres, Size: "huge"},
		"reserved database": {Name: "orders", Engine: EngineMariaDB, Databases: []Database{{Name: "dbaas_canary", Owner: "x"}}},
		"clickhouse size":   {Name: "events", Engine: EngineClickHouse},
		"ch optimizer":      {Name: "events", Engine: EngineClickHouse, Size: "t-2", Options: Options{Optimizer: true}},
		"observe not on":    {Name: "orders", Engine: EngineMariaDB, Options: Options{Observe: true}},
	} {
		if err := r.Validate(false); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	obs := CreateRequest{Name: "orders", Engine: EngineMariaDB, Options: Options{Observe: true}}
	if err := obs.Validate(true); err != nil {
		t.Errorf("observe should be accepted when ClickLens is installed: %v", err)
	}
}

func TestAuthAndProjectIsolation(t *testing.T) {
	h := newHarness(t, false)
	if c, _ := h.call("GET", "/v1/projects/demo/instances", "", nil); c != 401 {
		t.Errorf("no token: %d", c)
	}
	if c, _ := h.call("GET", "/v1/projects/demo/instances", "tok-rival", nil); c != 401 {
		t.Errorf("another project's token: %d", c)
	}
	if c, _ := h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "orders", Engine: EngineMariaDB}); c != 202 {
		t.Fatalf("create: %d", c)
	}
	// The rival project cannot see or touch demo's instance, and gets "not found", not "forbidden".
	if c, _ := h.call("GET", "/v1/projects/rival/instances/orders", "tok-rival", nil); c != 404 {
		t.Errorf("cross-project get: %d", c)
	}
	if c, _ := h.call("DELETE", "/v1/projects/rival/instances/orders", "tok-rival", nil); c != 404 {
		t.Errorf("cross-project delete: %d", c)
	}
	if c, b := h.call("GET", "/v1/projects/rival/instances", "tok-rival", nil); c != 200 || strings.Contains(string(b), "orders") {
		t.Errorf("rival listing leaks: %d %s", c, b)
	}
}

func TestCreateMariaDBWritesTheInstanceFileAndStartsTheInstaller(t *testing.T) {
	h := newHarness(t, false)
	c, b := h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{
		Name: "orders", Engine: EngineMariaDB, Size: "medium", Options: Options{Diagnose: true, Optimizer: true},
		Databases: []Database{{Name: "shop", Owner: "shop_owner"}},
	})
	if c != 202 {
		t.Fatalf("create: %d %s", c, b)
	}
	cm, err := h.kube.CoreV1().ConfigMaps("dbaas-catalog").Get(context.Background(), "instfile-orders", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	f := cm.Data["orders.yaml"]
	for _, want := range []string{"engine: mariadb", "size: medium", "nodeClass: aks-pv2", "oncallAgent:", "queryOptimizer:", "database: shop", "ops-triage", "owner: shop_owner"} {
		if !strings.Contains(f, want) {
			t.Errorf("instance file lacks %q:\n%s", want, f)
		}
	}
	j := h.jobs()
	if len(j) != 1 || j[0].Spec.Template.Spec.Containers[0].Command[1] != "apply" || j[0].Spec.Template.Spec.Containers[0].Command[2] != "orders" {
		t.Fatalf("expected one apply job: %+v", j)
	}
	if c, _ := h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "orders", Engine: EngineMariaDB}); c != 409 {
		t.Errorf("duplicate name: %d", c)
	}
	if c, _ := h.call("POST", "/v1/projects/rival/instances", "tok-rival", CreateRequest{Name: "orders", Engine: EnginePostgres}); c != 409 {
		t.Errorf("a name is unique across projects (the namespace is db-<name>): %d", c)
	}
}

func TestPostgresInstanceFileHasNoMariaDBNamespaceRule(t *testing.T) {
	h := newHarness(t, false)
	h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "ledger2", Engine: EnginePostgres, Options: Options{Diagnose: true}})
	cm, _ := h.kube.CoreV1().ConfigMaps("dbaas-catalog").Get(context.Background(), "instfile-ledger2", metav1.GetOptions{})
	if strings.Contains(cm.Data["ledger2.yaml"], "allowedNamespaces") || !strings.Contains(cm.Data["ledger2.yaml"], "oncallAgent") {
		t.Errorf("unexpected file:\n%s", cm.Data["ledger2.yaml"])
	}
}

func markJob(h *harness, cond batchv1.JobConditionType) {
	for _, j := range h.jobs() {
		j.Status.Conditions = []batchv1.JobCondition{{Type: cond, Status: corev1.ConditionTrue}}
		_, _ = h.kube.BatchV1().Jobs("dbaas-catalog").UpdateStatus(context.Background(), &j, metav1.UpdateOptions{})
	}
}

func mariadbCR(name string, ready bool) *unstructured.Unstructured {
	st := "False"
	if ready {
		st = "True"
	}
	return &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": "k8s.mariadb.com/v1alpha1", "kind": "MariaDB",
		"metadata": map[string]any{"name": name, "namespace": "db-" + name},
		"status":   map[string]any{"conditions": []any{map[string]any{"type": "Ready", "status": st, "message": "Running"}}},
	}}
}

func TestStateFollowsTheInstallerAndTheOperator(t *testing.T) {
	h := newHarness(t, false)
	h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "orders", Engine: EngineMariaDB})
	get := func() Instance {
		_, b := h.call("GET", "/v1/projects/demo/instances/orders", "tok-demo", nil)
		var in Instance
		_ = json.Unmarshal(b, &in)
		return in
	}
	h.srv.Reconcile(context.Background())
	if s := get().State; s != StateProvisioning {
		t.Fatalf("state %s", s)
	}
	// the Job is complete and the operator says Ready: ACTIVE
	_, _ = h.dyn.Resource(gvrMariaDB).Namespace("db-orders").Create(context.Background(), mariadbCR("orders", true), metav1.CreateOptions{})
	markJob(h, batchv1.JobComplete)
	h.srv.Reconcile(context.Background())
	if in := get(); in.State != StateActive {
		t.Fatalf("state %s (%s)", in.State, in.StateReason)
	}
	// connection needs ACTIVE and returns references, not passwords, unless asked
	h.kube.CoreV1().Secrets("db-orders").Create(context.Background(), &corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "orders-app-owner-credentials", Namespace: "db-orders"}, Data: map[string][]byte{"password": []byte("s3cret")}}, metav1.CreateOptions{})
	_, b := h.call("GET", "/v1/projects/demo/instances/orders/connection", "tok-demo", nil)
	if strings.Contains(string(b), "s3cret") || !strings.Contains(string(b), "orders-primary.db-orders.svc") || !strings.Contains(string(b), "orders-app-owner-credentials") {
		t.Errorf("connection: %s", b)
	}
	_, b = h.call("GET", "/v1/projects/demo/instances/orders/connection?reveal=true", "tok-demo", nil)
	if !strings.Contains(string(b), "s3cret") {
		t.Errorf("reveal: %s", b)
	}
}

func TestAFailedInstallerIsReportedAndConnectionIsRefused(t *testing.T) {
	h := newHarness(t, false)
	h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "orders", Engine: EnginePostgres})
	markJob(h, batchv1.JobFailed)
	h.srv.Reconcile(context.Background())
	in, _ := h.srv.Store.Get(context.Background(), "orders")
	if in.State != StateFailed {
		t.Fatalf("state %s", in.State)
	}
	if c, _ := h.call("GET", "/v1/projects/demo/instances/orders/connection", "tok-demo", nil); c != 409 {
		t.Errorf("connection of a failed instance: %d", c)
	}
}

func TestDeleteRunsTheRemovalAndDropsTheRecordWhenItFinishes(t *testing.T) {
	h := newHarness(t, false)
	h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "orders", Engine: EngineMariaDB})
	markJob(h, batchv1.JobComplete)
	if c, _ := h.call("DELETE", "/v1/projects/demo/instances/orders", "tok-demo", nil); c != 202 {
		t.Fatalf("delete: %d", c)
	}
	var del *batchv1.Job
	for _, j := range h.jobs() {
		if j.Labels[labelJobAction] == "delete" {
			jj := j
			del = &jj
		}
	}
	if del == nil {
		t.Fatal("no delete job")
	}
	if _, err := h.kube.CoreV1().ConfigMaps("dbaas-catalog").Get(context.Background(), "instfile-orders", metav1.GetOptions{}); err == nil {
		t.Error("the instance file must be gone, or a later apply would bring the instance back")
	}
	h.srv.Reconcile(context.Background())
	if _, err := h.srv.Store.Get(context.Background(), "orders"); err != nil {
		t.Fatal("the record must stay while the removal runs")
	}
	del.Status.Conditions = []batchv1.JobCondition{{Type: batchv1.JobComplete, Status: corev1.ConditionTrue}}
	_, _ = h.kube.BatchV1().Jobs("dbaas-catalog").UpdateStatus(context.Background(), del, metav1.UpdateOptions{})
	h.srv.Reconcile(context.Background())
	if _, err := h.srv.Store.Get(context.Background(), "orders"); err != ErrNotFound {
		t.Errorf("record after removal: %v", err)
	}
}

func TestClickHouseGoesThroughBasalt(t *testing.T) {
	var gotAuth, gotIdem, gotBody string
	state := "CREATING"
	basalt := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		switch {
		case r.Method == "POST" && r.URL.Path == "/v1/projects/demo/clusters":
			gotIdem = r.Header.Get("Idempotency-Key")
			var b bytes.Buffer
			_, _ = b.ReadFrom(r.Body)
			gotBody = b.String()
			w.WriteHeader(202)
			// Basalt answers with an Operation: its own id, and the cluster's in clusterId.
			_, _ = w.Write([]byte(`{"id":"op_77","clusterId":"cl_123","kind":"CREATE_CLUSTER","state":"PENDING"}`))
		case r.Method == "GET" && strings.HasSuffix(r.URL.Path, "/initialCredentials"):
			_, _ = w.Write([]byte(`{"username":"admin","password":"chpw"}`))
		case r.Method == "GET":
			_, _ = w.Write([]byte(`{"id":"cl_123","state":"` + state + `","endpoint":{"host":"cl_123.cell1.db.example.com","nativeTlsPort":9440,"httpsPort":8443,"caCertificate":"PEM"}}`))
		case r.Method == "DELETE":
			state = "DELETING"
			w.WriteHeader(202)
		}
	}))
	defer basalt.Close()
	h := newHarness(t, false)
	h.srv.Provisioners[EngineClickHouse] = NewBasaltProvisioner(basalt.URL, map[string]string{"demo": "basalt-tok"})
	c, b := h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "events", Engine: EngineClickHouse, Size: "t-2", Tier: "dedicated", Shards: 1, ReplicasPerShard: 2})
	if c != 202 {
		t.Fatalf("create: %d %s", c, b)
	}
	if gotAuth != "Bearer basalt-tok" || gotIdem == "" || !strings.Contains(gotBody, `"size":"t-2"`) || !strings.Contains(gotBody, `"replicasPerShard":2`) {
		t.Errorf("basalt call: auth=%q idem=%q body=%s", gotAuth, gotIdem, gotBody)
	}
	h.srv.Reconcile(context.Background())
	if in, _ := h.srv.Store.Get(context.Background(), "events"); in.State != StateProvisioning || in.ExternalID != "cl_123" {
		t.Fatalf("%+v", in)
	}
	state = "ACTIVE"
	h.srv.Reconcile(context.Background())
	_, b = h.call("GET", "/v1/projects/demo/instances/events/connection?reveal=true", "tok-demo", nil)
	for _, want := range []string{"cl_123.cell1.db.example.com", "9440", "PEM", "chpw"} {
		if !strings.Contains(string(b), want) {
			t.Errorf("connection lacks %q: %s", want, b)
		}
	}
	h.call("DELETE", "/v1/projects/demo/instances/events", "tok-demo", nil)
	if in, _ := h.srv.Store.Get(context.Background(), "events"); in.State != StateDeleting {
		t.Errorf("state %s", in.State)
	}
}

func TestClickHouseWithoutBasaltIsRefused(t *testing.T) {
	h := newHarness(t, false)
	if c, _ := h.call("POST", "/v1/projects/demo/instances", "tok-demo", CreateRequest{Name: "events", Engine: EngineClickHouse, Size: "t-2"}); c != 422 {
		t.Errorf("clickhouse without Basalt: %d", c)
	}
}
