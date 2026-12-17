package main

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

var (
	ErrNotFound = errors.New("instance not found")
	ErrExists   = errors.New("an instance with this name already exists")
)

// Store keeps the catalog's records.
type Store interface {
	Create(ctx context.Context, in Instance) error
	Get(ctx context.Context, name string) (Instance, error)
	Put(ctx context.Context, in Instance) error
	List(ctx context.Context, project string) ([]Instance, error)
	Delete(ctx context.Context, name string) error
}

const (
	labelRecord  = "dbaas.local/catalog-record"
	labelProject = "dbaas.local/project"
)

// ConfigMapStore keeps one ConfigMap per instance in the catalog's namespace: no database of its own, and the record
// survives a restart of the service. Names are unique across projects, because the instance's namespace is db-<name>.
type ConfigMapStore struct {
	kube kubernetes.Interface
	ns   string
}

func NewConfigMapStore(kube kubernetes.Interface, ns string) *ConfigMapStore {
	return &ConfigMapStore{kube: kube, ns: ns}
}

func recordName(name string) string { return "inst-" + name }

func (s *ConfigMapStore) toConfigMap(in Instance) (*corev1.ConfigMap, error) {
	b, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	return &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{
			Name:      recordName(in.Name),
			Namespace: s.ns,
			Labels:    map[string]string{labelRecord: "true", labelProject: in.Project},
		},
		Data: map[string]string{"instance.json": string(b)},
	}, nil
}

func fromConfigMap(cm *corev1.ConfigMap) (Instance, error) {
	var in Instance
	err := json.Unmarshal([]byte(cm.Data["instance.json"]), &in)
	return in, err
}

func (s *ConfigMapStore) Create(ctx context.Context, in Instance) error {
	now := time.Now().UTC()
	in.CreatedAt, in.UpdatedAt = now, now
	cm, err := s.toConfigMap(in)
	if err != nil {
		return err
	}
	_, err = s.kube.CoreV1().ConfigMaps(s.ns).Create(ctx, cm, metav1.CreateOptions{})
	if apierrors.IsAlreadyExists(err) {
		return ErrExists
	}
	return err
}

func (s *ConfigMapStore) Get(ctx context.Context, name string) (Instance, error) {
	cm, err := s.kube.CoreV1().ConfigMaps(s.ns).Get(ctx, recordName(name), metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return Instance{}, ErrNotFound
	}
	if err != nil {
		return Instance{}, err
	}
	return fromConfigMap(cm)
}

func (s *ConfigMapStore) Put(ctx context.Context, in Instance) error {
	in.UpdatedAt = time.Now().UTC()
	cm, err := s.toConfigMap(in)
	if err != nil {
		return err
	}
	_, err = s.kube.CoreV1().ConfigMaps(s.ns).Update(ctx, cm, metav1.UpdateOptions{})
	if apierrors.IsNotFound(err) {
		return ErrNotFound
	}
	return err
}

func (s *ConfigMapStore) List(ctx context.Context, project string) ([]Instance, error) {
	sel := labelRecord + "=true"
	if project != "" {
		sel += "," + labelProject + "=" + project
	}
	l, err := s.kube.CoreV1().ConfigMaps(s.ns).List(ctx, metav1.ListOptions{LabelSelector: sel})
	if err != nil {
		return nil, err
	}
	out := make([]Instance, 0, len(l.Items))
	for i := range l.Items {
		in, err := fromConfigMap(&l.Items[i])
		if err != nil {
			continue
		}
		out = append(out, in)
	}
	return out, nil
}

func (s *ConfigMapStore) Delete(ctx context.Context, name string) error {
	err := s.kube.CoreV1().ConfigMaps(s.ns).Delete(ctx, recordName(name), metav1.DeleteOptions{})
	if apierrors.IsNotFound(err) {
		return ErrNotFound
	}
	return err
}
