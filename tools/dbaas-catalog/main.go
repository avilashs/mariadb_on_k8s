// Command dbaas-catalog is the front door of the database platform: a project asks for a MariaDB, PostgreSQL or
// ClickHouse instance and gets an endpoint and credentials. It does not run databases itself. MariaDB and PostgreSQL
// are installed by the platform's own installer in a Job (the same charts and scripts as the instance files), ClickHouse
// by Basalt's API. Add-ons (on-call agent, query optimizer, ClickLens) are options of the request.
package main

import (
	"context"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"time"

	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

func env(name, def string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return def
}

// pairs parses "project:token,project:token".
func pairs(s string) map[string]string {
	out := map[string]string{}
	for _, p := range strings.Split(s, ",") {
		if k, v, ok := strings.Cut(strings.TrimSpace(p), ":"); ok && k != "" && v != "" {
			out[k] = v
		}
	}
	return out
}

func kubeConfig() (*rest.Config, error) {
	if os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
		return rest.InClusterConfig()
	}
	return clientcmd.NewNonInteractiveDeferredLoadingClientConfig(clientcmd.NewDefaultClientConfigLoadingRules(), nil).ClientConfig()
}

func main() {
	tokens := pairs(os.Getenv("CATALOG_TOKENS"))
	if len(tokens) == 0 {
		log.Fatal("CATALOG_TOKENS is empty: set project:token pairs (the service will not start without one)")
	}
	cfg, err := kubeConfig()
	if err != nil {
		log.Fatalf("kubernetes: %v", err)
	}
	kube := kubernetes.NewForConfigOrDie(cfg)
	dyn := dynamic.NewForConfigOrDie(cfg)
	ns := env("CATALOG_NAMESPACE", "dbaas-catalog")

	provs := map[string]Provisioner{}
	plat := NewPlatformProvisioner(kube, dyn, PlatformConfig{
		Namespace: ns, InstallerImage: env("CATALOG_INSTALLER_IMAGE", "dbaas/installer:dev"),
		InstallerSA: env("CATALOG_INSTALLER_SA", "dbaas-installer"), Env: env("CATALOG_ENV", "aks-rehearsal"),
		NodeClass: env("CATALOG_NODE_CLASS", "aks-pv2"), CanaryImage: os.Getenv("CATALOG_CANARY_IMAGE"),
		ImagePullSecrets: strings.Fields(env("CATALOG_PULL_SECRETS", "")),
	})
	provs[EngineMariaDB], provs[EnginePostgres] = plat, plat
	if u := os.Getenv("BASALT_URL"); u != "" {
		provs[EngineClickHouse] = NewBasaltProvisioner(strings.TrimRight(u, "/"), pairs(os.Getenv("BASALT_TOKENS")))
	}

	srv := &Server{Store: NewConfigMapStore(kube, ns), Provisioners: provs, Tokens: tokens, ObserveEnabled: env("CATALOG_OBSERVE", "false") == "true"}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	go srv.RunReconciler(ctx, 10*time.Second)

	hs := &http.Server{Addr: env("CATALOG_LISTEN", ":8080"), Handler: srv.Handler(), ReadHeaderTimeout: 10 * time.Second}
	go func() { <-ctx.Done(); _ = hs.Shutdown(context.Background()) }()
	log.Printf("dbaas-catalog on %s, %d project(s), engines: %d", hs.Addr, len(tokens), len(provs))
	if err := hs.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
