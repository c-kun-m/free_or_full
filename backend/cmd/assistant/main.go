// Command assistant serves an isolated simulator or explicitly enabled models.
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"syscall"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/gateway"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/localrag"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/providers"
	"phoneassistant/internal/research"
	"phoneassistant/internal/retrieval"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

func certificate(path string) (tls.Certificate, error) {
	if _, err := os.Stat(path); os.IsNotExist(err) {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return tls.Certificate{}, err
		}
		serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
		if err != nil {
			return tls.Certificate{}, err
		}
		now := time.Now()
		leaf := &x509.Certificate{
			SerialNumber: serial, Subject: pkix.Name{CommonName: "Phone Assistant"},
			NotBefore: now.Add(-time.Hour), NotAfter: now.AddDate(1, 0, 0),
			KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			DNSNames: []string{"localhost"},
		}
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			return tls.Certificate{}, err
		}
		for _, addr := range addrs {
			if ip, ok := addr.(*net.IPNet); ok {
				leaf.IPAddresses = append(leaf.IPAddresses, ip.IP)
			}
		}
		der, err := x509.CreateCertificate(rand.Reader, leaf, leaf, &key.PublicKey, key)
		if err != nil {
			return tls.Certificate{}, err
		}
		pk, err := x509.MarshalPKCS8PrivateKey(key)
		if err != nil {
			return tls.Certificate{}, err
		}
		content := append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: pk})...)
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return tls.Certificate{}, err
		}
		_, err = f.Write(content)
		closeErr := f.Close()
		if err != nil || closeErr != nil {
			return tls.Certificate{}, errors.Join(err, closeErr)
		}
	}
	return tls.LoadX509KeyPair(path, path)
}

func version() string {
	rev := ""
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, item := range info.Settings {
			if item.Key == "vcs.revision" && len(item.Value) >= 12 {
				rev = " " + item.Value[:12]
			}
			if item.Key == "vcs.modified" && item.Value == "true" {
				rev += "-dirty"
			}
		}
	}
	return "Phone Assistant 0.10.0 " + runtime.GOOS + "/" + runtime.GOARCH + rev
}

func run(ctx context.Context, args []string, out io.Writer) error {
	options := flag.NewFlagSet("assistant", flag.ContinueOnError)
	options.SetOutput(out)
	showVersion := options.Bool("version", false, "Print version and exit")
	listDevices := options.Bool("list-devices", false, "List paired device IDs in this data directory while the service is stopped")
	revoke := options.String("revoke-device", "", "Revoke one exact device ID offline and exit")
	demo := options.Bool("demo", false, "Use the isolated offline simulator")
	listen := options.String("listen", "127.0.0.1:4319", "HTTPS address")
	dir := options.String("data", "", "Private service data directory")
	open := options.String("openai", "", "Comma-separated chat models (OPENAI_API_KEY)")
	google := options.String("gemini", "", "Comma-separated chat models (GEMINI_API_KEY)")
	deep := options.String("deepseek", "", "DeepSeek chat models (default when no provider specified: "+modelid.DefaultDeepSeek+" with DEEPSEEK_API_KEY or ds-apikey)")
	deepVision := options.Bool("deepseek-vision", false, "Allow one-shot DeepSeek Flash photo questions with separate phone approval")
	local := options.String("ollama-local", "", "Local-only Ollama models for chat and analysis")
	vision := options.String("ollama-vision", "", "Opt in to one-photo questions for a subset of --ollama-local")
	embedding := options.String("ollama-embedding", "", "Opt in to per-question local memory reranking with one installed embedding model")
	ragDir := options.String("rag-dir", "", "Enable user-managed indexed memory using the verified offline BGE installation in this directory")
	ragOllama := options.Bool("rag-ollama", false, "Enable indexed memory with the chosen --ollama-embedding model and a trusted offline daemon")
	prepare := options.Bool("prepare-local", false, "Run synthetic probes on one explicitly selected local chat model and optional vision and embedding capabilities, then exit")
	daily := options.Int64("deepseek-daily-fen", 0, "CNY billing only: shared background daily cap in fen, also requires monthly cap")
	monthly := options.Int64("deepseek-monthly-fen", 0, "CNY billing only: shared background monthly cap in fen")
	usd := options.String("usd-models", "", "Comma-separated pinned background API IDs, with openai/ or gemini/ prefix")
	cents := options.Int64("usd-daily-cents", 0, "Shared daily background limit in US cents, also requires monthly cap and --usd-models")
	monthCents := options.Int64("usd-monthly-cents", 0, "Shared monthly background limit in US cents")
	researchIndex := options.Bool("research-index", false, "Enable separately authorized local hybrid library goals with --research-dir and --rag-dir")
	folder := options.String("research-dir", "", "Dedicated public .md/.txt library for local research only")
	web := options.String("research-web", "", "Public search provider: wikipedia-zh, wikipedia-en or searxng:<public-host>")
	webDaily := options.Int("web-daily", 0, "Shared daily web operations (1-1000, opt-in only)")
	codexBin := options.String("codex-bin", "", "Absolute path to trusted Codex executable for isolated questions")
	codexHome := options.String("codex-profile-dir", "", "Private, dedicated, signed-in Codex profile (absolute path)")
	codexModel := options.String("codex-model", "", "Model for read-only Codex questions")
	codexDaily := options.Int("codex-daily", 0, "Shared daily Codex turn cap (1-100, not a currency cap)")
	if err := options.Parse(args); err != nil {
		return err
	}
	if *showVersion {
		if len(args) != 1 {
			return errors.New("--version must be used alone")
		}
		_, err := fmt.Fprintln(out, version())
		return err
	}
	var preparing, incompatible bool
	options.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "prepare-local":
			preparing = true
		case "ollama-local", "ollama-vision", "ollama-embedding":
			if f.Value.String() == "" {
				incompatible = true
			}
		default:
			incompatible = true
		}
	})
	if preparing && (!*prepare || incompatible || *local == "" || options.NArg() != 0) {
		return errors.New("--prepare-local accepts one --ollama-local model and only optional --ollama-vision and --ollama-embedding")
	}
	var hasRevoke, serviceFlags, explicitProvider, emptyRAGDir bool
	options.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "rag-dir":
			emptyRAGDir = *ragDir == ""
		case "openai", "gemini", "ollama-local", "ollama-vision", "ollama-embedding", "deepseek":
			explicitProvider = true
		}
		switch f.Name {
		case "revoke-device":
			hasRevoke = true
		case "list-devices", "data", "demo":
		default:
			serviceFlags = true
		}
	})
	if hasRevoke && *revoke == "" {
		return errors.New("a full device ID is required")
	}
	if *listDevices || *revoke != "" {
		if serviceFlags || options.NArg() != 0 || *listDevices && *revoke != "" {
			return errors.New("choose --list-devices or --revoke-device <id> with only --data and optional --demo")
		}
		mode := "live"
		if *demo {
			mode = "demo"
		}
		if *dir == "" {
			*dir = filepath.Join(".local", "go-"+mode)
		}
		devices, err := storage.OfflineDevices(filepath.Join(*dir, "go-"+mode+".sqlite"), *revoke)
		if err != nil {
			return err
		}
		return json.NewEncoder(out).Encode(devices)
	}
	if *researchIndex && (*folder == "" || *ragDir == "") {
		return errors.New("--research-index requires both --research-dir and --rag-dir")
	}
	if emptyRAGDir || *ragOllama && (*ragDir != "" || *embedding == "") || *demo && (*ragDir != "" || *ragOllama) {
		return errors.New("choose --rag-dir <installation> or --rag-ollama with --ollama-embedding in live mode")
	}
	caps := budget.ToolCaps{WebProvider: *web, WebDaily: *webDaily, CodexModel: *codexModel, CodexDaily: *codexDaily}
	if !(budget.HostLimits{ToolCaps: caps}).Valid() || *codexDaily == 0 && (*codexBin != "" || *codexHome != "") {
		return errors.New("research tools need a named provider or model and its daily limit")
	}
	limits := budget.HostLimits{ToolCaps: caps, USDModels: *usd, DailyCents: *cents, MonthlyCents: *monthCents, DailyFen: *daily, MonthlyFen: *monthly, Library: *folder != ""}
	if !limits.USDValid() {
		return errors.New("USD background requires supported model IDs and both USD caps covering the largest reserve (3 cents for GPT nano, 31 for GPT mini, 37 for Gemini Lite)")
	}
	if !limits.Valid() {
		return errors.New("DeepSeek CNY caps require both day and month, each 211 to 100000000 fen")
	}
	var client *providers.Client
	mode := "demo"
	if options.NArg() != 0 {
		return errors.New("unexpected positional argument")
	}
	if *demo {
		if *open != "" || *google != "" || *local != "" || *vision != "" || *embedding != "" || *deep != "" || *deepVision || limits.Library || limits.Paid() || limits.USDModels != "" || caps != (budget.ToolCaps{}) {
			return errors.New("--demo cannot be combined with live models")
		}
	} else {
		mode = "live"
		// An explicit local-only configuration never inherits a cloud key.
		// Empty or incomplete Ollama flags must not enable cloud chat either.
		if !explicitProvider {
			*deep = modelid.DefaultDeepSeek
		}
		var err error
		client, err = providers.New(*open, *google, *local, *deep, os.Getenv)
		if err != nil {
			return err
		}
		if err := client.ConfigureVision(*vision); err != nil {
			return err
		}
		if *deepVision {
			if err := client.EnableDeepSeekVision(); err != nil {
				return err
			}
		}
		if *embedding != "" {
			if *local == "" && !slices.ContainsFunc(client.Models(), modelid.DeepSeekChat) {
				return errors.New("--ollama-embedding requires local chat or explicitly enabled DeepSeek Flash or Pro")
			}
			if err := client.ConfigureEmbedding(*embedding); err != nil {
				return err
			}
		}
	}
	if preparing {
		report, err := client.PrepareLocal(ctx)
		if err != nil {
			return err
		}
		return json.NewEncoder(out).Encode(report)
	}
	if limits.Paid() && !slices.Contains(client.Models(), budget.Flash) {
		return errors.New("background CNY limits require --deepseek deepseek-flash")
	}
	for _, model := range limits.USDModelIDs() {
		if !slices.Contains(client.Models(), model) {
			return errors.New("USD background model must also be enabled with --openai or --gemini and its API key")
		}
	}
	var tools []research.Tool
	if caps.WebDaily > 0 {
		t, e := research.NewWeb(caps.WebProvider)
		if e != nil {
			return errors.New("invalid public search provider")
		}
		tools = append(tools, t)
	}
	if caps.CodexDaily > 0 {
		t, e := research.NewCodex(*codexBin, *codexHome, caps.CodexModel)
		if e != nil {
			return errors.New("invalid Codex executable or dedicated profile")
		}
		tools = append(tools, t)
	}
	var encoder retrieval.Encoder
	if *ragOllama {
		encoder = client
	} else if *ragDir != "" {
		if *local == "" && !slices.ContainsFunc(client.Models(), modelid.DeepSeekChat) {
			return errors.New("--rag-dir requires local chat or DeepSeek Flash or Pro")
		}
		worker, err := localrag.Open(ctx, *ragDir)
		if err != nil {
			return err
		}
		defer worker.Close()
		encoder = worker
	}
	var lib scheduler.Library
	if limits.Library {
		directory, err := research.New(*folder)
		if err != nil {
			return errors.New("unavailable or unsafe research directory")
		}
		defer directory.Close()
		if *researchIndex {
			directory.EnableIndex(encoder)
		}
		lib = directory
	}
	if *dir == "" {
		*dir = filepath.Join(".local", "go-"+mode)
	}
	if err := os.MkdirAll(*dir, 0700); err != nil {
		return err
	}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	cert, err := certificate(filepath.Join(*dir, mode+"-identity.pem"))
	if err != nil {
		return err
	}
	db, err := storage.Open(filepath.Join(*dir, "go-"+mode+".sqlite"))
	if err != nil {
		return err
	}
	defer db.DB.Close()
	var rt *harness.Runtime
	var jobs *scheduler.Scheduler
	if *demo {
		rt = harness.New(db, harness.DemoModel{})
		jobs, err = scheduler.New(db.DB)
	} else {
		rt = harness.NewLive(db, client, client.Models())
		rt.UseIndex(encoder)
		jobs, err = scheduler.NewConfigured(db.DB, client, client.Background(), limits, lib, tools...)
	}
	defer rt.Close()
	if err != nil {
		return err
	}
	defer jobs.Close()
	checkCtx, cancelChecks := context.WithCancel(ctx)
	doneChecks := make(chan struct{})
	go func() { defer close(doneChecks); jobs.Run(checkCtx) }()
	defer func() { cancelChecks(); <-doneChecks }()
	api, code := gateway.New(ctx, db, rt)
	api.RegisterAnalysis(jobs)
	srv := &http.Server{Handler: api, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, IdleTimeout: 90 * time.Second,
		TLSConfig: &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}}
	if *demo {
		// Observe the actual pinned connection after all initialization.
		// The paired benchmark checks this before timing either host.
		var journal string
		var synchronous int
		if err := db.DB.QueryRow("PRAGMA journal_mode").Scan(&journal); err != nil {
			return err
		}
		if err := db.DB.QueryRow("PRAGMA synchronous").Scan(&synchronous); err != nil {
			return err
		}
		fmt.Fprintln(out, "Phone Assistant · OFFLINE DEMO · no external actions")
		fmt.Fprintf(out, "SQLite: journal=%s synchronous=%d\n", journal, synchronous)
	} else {
		fmt.Fprintln(out, "Phone Assistant · LIVE · configured cloud chat may incur API charges")
		if slices.Contains(client.Models(), modelid.Flash) {
			fmt.Fprintln(out, "Recommended chat: DeepSeek Flash (phone confirmation required)")
		}
		if *deepVision {
			fmt.Fprintln(out, "DeepSeek Flash photos: one-shot phone consent required")
		}
		for _, s := range jobs.ToolSpecs() {
			fmt.Fprintf(out, "Research tool %s requires device quota and separate plan approval\n", s.Target)
		}
		if limits.USDModels != "" {
			fmt.Fprintf(out, "Text-only USD background available by device opt-in, shared caps %d cents/day and %d cents/month\n", *cents, *monthCents)
		}
		if limits.Paid() {
			fmt.Fprintf(out, "DeepSeek Flash background available by device opt-in (CNY), shared caps %d fen/day and %d fen/month\n", *daily, *monthly)
		}
	}
	fmt.Fprintln(out, "Pairing code (one use, 5 minutes):", code)
	fmt.Fprintf(out, "TLS certificate SHA-256: %x\n", sha256.Sum256(cert.Certificate[0]))
	fmt.Fprintf(out, "Address: https://%s\n", listener.Addr())
	done := make(chan error, 1)
	go func() { done <- srv.ServeTLS(listener, "", "") }()
	select {
	case err := <-done:
		return err
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return srv.Shutdown(shutdown)
	}
}
func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdout); err != nil && !errors.Is(err, flag.ErrHelp) {
		log.Fatal(err)
	}
}
