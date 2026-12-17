package main

import (
	"context"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"sigs.k8s.io/yaml"
)

// PlatformConfig is how the catalog installs MariaDB and PostgreSQL instances: it runs this repository's own installer
// (hack/dbaas-apply.sh, which wraps hack/instances-up.sh) in a Job, so the catalog and the instance files of the
// platform produce the same instances.
type PlatformConfig struct {
	Namespace        string // the catalog's namespace (records, instance files, Jobs)
	InstallerImage   string
	InstallerSA      string
	ImagePullSecrets []string
	Env              string // environments/<Env>
	NodeClass        string // node class of the instances (storage and node pool)
	CanaryImage      string
}

type PlatformProvisioner struct {
	kube kubernetes.Interface
	dyn  dynamic.Interface
	cfg  PlatformConfig
}

func NewPlatformProvisioner(kube kubernetes.Interface, dyn dynamic.Interface, cfg PlatformConfig) *PlatformProvisioner {
	return &PlatformProvisioner{kube: kube, dyn: dyn, cfg: cfg}
}

var (
	gvrMariaDB = schema.GroupVersionResource{Group: "k8s.mariadb.com", Version: "v1alpha1", Resource: "mariadbs"}
	gvrCNPG    = schema.GroupVersionResource{Group: "postgresql.cnpg.io", Version: "v1", Resource: "clusters"}
)

const (
	labelInstance  = "dbaas.local/catalog-instance"
	labelInstFile  = "dbaas.local/catalog-instance-file"
	labelJobAction = "dbaas.local/catalog-action"
)

// InstanceFile renders the instance file of the platform (environments/<env>/instances/<name>.yaml).
func (p *PlatformProvisioner) InstanceFile(in Instance) ([]byte, error) {
	f := map[string]any{
		"name":      in.Name,
		"engine":    in.Engine,
		"size":      in.Size,
		"replicas":  in.Replicas,
		"nodeClass": p.cfg.NodeClass,
		"backup":    map[string]any{"enabled": true},
	}
	dbs := make([]map[string]string, 0, len(in.Databases))
	for _, d := range in.Databases {
		dbs = append(dbs, map[string]string{"name": d.Name, "owner": d.Owner})
	}
	access := map[string]any{"databases": dbs}
	if in.Options.Diagnose && in.Engine == EngineMariaDB {
		access["allowedNamespaces"] = []string{"ops-triage"} // the agent's namespace may connect (network policy)
	}
	f["access"] = access
	if in.Options.Diagnose {
		f["oncallAgent"] = map[string]any{"enabled": true}
	}
	if in.Options.Optimizer {
		f["queryOptimizer"] = map[string]any{"enabled": true, "database": in.Databases[0].Name}
	}
	return yaml.Marshal(f)
}

func (p *PlatformProvisioner) Create(ctx context.Context, in *Instance) error {
	file, err := p.InstanceFile(*in)
	if err != nil {
		return err
	}
	cm := &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name: "instfile-" + in.Name, Namespace: p.cfg.Namespace,
			Labels: map[string]string{labelInstFile: "true", labelInstance: in.Name},
		},
		Data: map[string]string{in.Name + ".yaml": string(file)},
	}
	if _, err := p.kube.CoreV1().ConfigMaps(p.cfg.Namespace).Create(ctx, cm, metav1.CreateOptions{}); err != nil {
		if !apierrors.IsAlreadyExists(err) {
			return err
		}
		if _, err := p.kube.CoreV1().ConfigMaps(p.cfg.Namespace).Update(ctx, cm, metav1.UpdateOptions{}); err != nil {
			return err
		}
	}
	return p.startJob(ctx, in.Name, "apply")
}

func (p *PlatformProvisioner) startJob(ctx context.Context, name, action string) error {
	backoff, ttl := int32(0), int32(24*3600)
	pull := make([]corev1.LocalObjectReference, 0, len(p.cfg.ImagePullSecrets))
	for _, s := range p.cfg.ImagePullSecrets {
		pull = append(pull, corev1.LocalObjectReference{Name: s})
	}
	job := &batchv1.Job{
		ObjectMeta: metav1.ObjectMeta{
			Name:      fmt.Sprintf("install-%s-%s-%d", name, action, jobSeq.Add(1)+time.Now().UnixMicro()),
			Namespace: p.cfg.Namespace,
			Labels:    map[string]string{labelInstance: name, labelJobAction: action},
		},
		Spec: batchv1.JobSpec{
			BackoffLimit:            &backoff,
			TTLSecondsAfterFinished: &ttl,
			Template: corev1.PodTemplateSpec{
				ObjectMeta: metav1.ObjectMeta{Labels: map[string]string{labelInstance: name}},
				Spec: corev1.PodSpec{
					RestartPolicy:      corev1.RestartPolicyNever,
					ServiceAccountName: p.cfg.InstallerSA,
					ImagePullSecrets:   pull,
					Containers: []corev1.Container{{
						Name:    "installer",
						Image:   p.cfg.InstallerImage,
						Command: []string{"/opt/dbaas/hack/dbaas-apply.sh", action, name},
						Env: []corev1.EnvVar{
							{Name: "ENV", Value: p.cfg.Env},
							{Name: "CATALOG_NAMESPACE", Value: p.cfg.Namespace},
							{Name: "CANARY_IMAGE", Value: p.cfg.CanaryImage},
							{Name: "IN_CLUSTER", Value: "true"},
						},
					}},
				},
			},
		},
	}
	_, err := p.kube.BatchV1().Jobs(p.cfg.Namespace).Create(ctx, job, metav1.CreateOptions{})
	return err
}

// latestJob returns the newest Job of the instance, or nil.
func (p *PlatformProvisioner) latestJob(ctx context.Context, name string) (*batchv1.Job, error) {
	l, err := p.kube.BatchV1().Jobs(p.cfg.Namespace).List(ctx, metav1.ListOptions{LabelSelector: labelInstance + "=" + name})
	if err != nil || len(l.Items) == 0 {
		return nil, err
	}
	// The newest Job has the largest number at the end of its name.
	sort.Slice(l.Items, func(i, j int) bool { return jobNumber(l.Items[i].Name) > jobNumber(l.Items[j].Name) })
	return &l.Items[0], nil
}

var jobSeq atomic.Int64

func jobNumber(name string) int64 {
	n, _ := strconv.ParseInt(name[strings.LastIndex(name, "-")+1:], 10, 64)
	return n
}

func jobDone(j *batchv1.Job) (finished, failed bool) {
	for _, c := range j.Status.Conditions {
		if c.Status != corev1.ConditionTrue {
			continue
		}
		if c.Type == batchv1.JobComplete {
			return true, false
		}
		if c.Type == batchv1.JobFailed {
			return true, true
		}
	}
	return false, false
}

// engineReady reads the operator's own status: the MariaDB resource, or the CloudNativePG cluster.
func (p *PlatformProvisioner) engineReady(ctx context.Context, in Instance) (ready bool, reason string, found bool, err error) {
	ns := "db-" + in.Name
	if in.Engine == EngineMariaDB {
		u, err := p.dyn.Resource(gvrMariaDB).Namespace(ns).Get(ctx, in.Name, metav1.GetOptions{})
		if apierrors.IsNotFound(err) {
			return false, "", false, nil
		}
		if err != nil {
			return false, "", false, err
		}
		conds, _, _ := unstructured.NestedSlice(u.Object, "status", "conditions")
		for _, c := range conds {
			m, _ := c.(map[string]any)
			if m["type"] == "Ready" {
				msg, _ := m["message"].(string)
				return m["status"] == "True", msg, true, nil
			}
		}
		return false, "no Ready condition yet", true, nil
	}
	u, err := p.dyn.Resource(gvrCNPG).Namespace(ns).Get(ctx, in.Name, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return false, "", false, nil
	}
	if err != nil {
		return false, "", false, err
	}
	phase, _, _ := unstructured.NestedString(u.Object, "status", "phase")
	want, _, _ := unstructured.NestedInt64(u.Object, "spec", "instances")
	have, _, _ := unstructured.NestedInt64(u.Object, "status", "readyInstances")
	return phase == "Cluster in healthy state" && have == want && want > 0, phase, true, nil
}

func (p *PlatformProvisioner) Observe(ctx context.Context, in *Instance) (bool, error) {
	job, err := p.latestJob(ctx, in.Name)
	if err != nil {
		return false, err
	}
	var finished, failed bool
	if job != nil {
		finished, failed = jobDone(job)
	}
	if in.State == StateDeleting {
		switch {
		case job == nil:
			return true, nil
		case finished && !failed:
			return true, nil
		case failed:
			in.State, in.StateReason = StateFailed, "removal failed: see the Job "+job.Name
		}
		return false, nil
	}
	if failed {
		in.State, in.StateReason = StateFailed, "install failed: see the Job "+job.Name
		return false, nil
	}
	ready, reason, found, err := p.engineReady(ctx, *in)
	if err != nil {
		return false, err
	}
	switch {
	case found && ready && finished:
		in.State, in.StateReason = StateActive, ""
	default:
		in.State = StateProvisioning
		if found {
			in.StateReason = reason
		} else {
			in.StateReason = "installing"
		}
	}
	return false, nil
}

func (p *PlatformProvisioner) Delete(ctx context.Context, in *Instance) error {
	if err := p.kube.CoreV1().ConfigMaps(p.cfg.Namespace).Delete(ctx, "instfile-"+in.Name, metav1.DeleteOptions{}); err != nil && !apierrors.IsNotFound(err) {
		return err
	}
	in.State, in.StateReason = StateDeleting, "removing"
	return p.startJob(ctx, in.Name, "delete")
}

func (p *PlatformProvisioner) Connection(ctx context.Context, in Instance, reveal bool) (*Connection, error) {
	ns := "db-" + in.Name
	c := &Connection{TLS: true}
	if in.Engine == EngineMariaDB {
		c.Host, c.Port = fmt.Sprintf("%s-primary.%s.svc", in.Name, ns), 3306
		c.CASecret = &SecretRef{Namespace: ns, Name: in.Name + "-ca-bundle", Key: "ca.crt"}
	} else {
		c.Host, c.Port = fmt.Sprintf("%s-rw.%s.svc", in.Name, ns), 5432
		c.CASecret = &SecretRef{Namespace: ns, Name: in.Name + "-ca", Key: "ca.crt"}
	}
	seen := map[string]bool{}
	for _, d := range in.Databases {
		if seen[d.Owner] {
			continue
		}
		seen[d.Owner] = true
		u := UserConn{Name: d.Owner, PasswordSecret: &SecretRef{Namespace: ns, Name: fmt.Sprintf("%s-%s-credentials", in.Name, strings.ReplaceAll(d.Owner, "_", "-")), Key: "password"}}
		if reveal {
			s, err := p.kube.CoreV1().Secrets(ns).Get(ctx, u.PasswordSecret.Name, metav1.GetOptions{})
			if err == nil {
				u.Password = string(s.Data["password"])
			}
		}
		c.Users = append(c.Users, u)
	}
	return c, nil
}
