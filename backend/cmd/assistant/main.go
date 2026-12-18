// Command assistant is the isolated S1/S2 demo service. No provider keys,
// desktop credentials or legacy service data are loaded.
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
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"phoneassistant/internal/gateway"
	"phoneassistant/internal/harness"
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
			SerialNumber: serial, Subject: pkix.Name{CommonName: "Phone Assistant Demo"},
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

func run() error {
	demo := flag.Bool("demo", false, "Use the isolated offline simulator")
	listen := flag.String("listen", "127.0.0.1:4319", "HTTPS address")
	dir := flag.String("data", ".local/go-demo", "Private demo data directory")
	flag.Parse()
	if !*demo {
		return errors.New("only offline --demo mode is available")
	}
	if err := os.MkdirAll(*dir, 0700); err != nil {
		return err
	}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		return err
	}
	defer listener.Close()
	cert, err := certificate(filepath.Join(*dir, "demo-identity.pem"))
	if err != nil {
		return err
	}
	db, err := storage.Open(filepath.Join(*dir, "go-demo.sqlite"))
	if err != nil {
		return err
	}
	defer db.DB.Close()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	rt := harness.New(db, harness.DemoModel{})
	defer rt.Close()
	api, code := gateway.New(ctx, db, rt)
	demoJobs, err := scheduler.New(db.DB)
	if err != nil {
		return err
	}
	defer demoJobs.Close()
	api.RegisterDemo(demoJobs)
	srv := &http.Server{Handler: api, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 15 * time.Second, IdleTimeout: 90 * time.Second,
		TLSConfig: &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}}
	fmt.Println("Phone Assistant · OFFLINE DEMO · no external actions")
	fmt.Println("Pairing code (one use, 5 minutes):", code)
	fmt.Printf("TLS certificate SHA-256: %x\n", sha256.Sum256(cert.Certificate[0]))
	fmt.Printf("Address: https://%s\n", listener.Addr())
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
	if err := run(); err != nil {
		log.Fatal(err)
	}
}
