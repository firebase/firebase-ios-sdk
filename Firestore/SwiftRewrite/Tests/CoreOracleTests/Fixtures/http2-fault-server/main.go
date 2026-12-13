package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

type connIDKey struct{}

var (
	globalConnCounter atomic.Int64
	activeConnCounter atomic.Int64
	aiaCanaryHits     atomic.Int64
	sharedOneKBFrame   []byte
	sharedBigPayload   []byte
	sharedBigSHA256    string
	sharedGzip2MBFrame []byte
)

func initSharedPayloads() {
	oneKB := make([]byte, 1024)
	for i := range oneKB {
		oneKB[i] = byte((i * 31) & 0xff)
	}
	sharedOneKBFrame = grpcFrame(oneKB)

	const size17MiB = 17 * 1024 * 1024
	sharedBigPayload = make([]byte, size17MiB)
	for i := range sharedBigPayload {
		sharedBigPayload[i] = byte((i*17 + 3) & 0xff)
	}
	sum := sha256.Sum256(sharedBigPayload)
	sharedBigSHA256 = hex.EncodeToString(sum[:])

	var gzBuf bytes.Buffer
	gzw := gzip.NewWriter(&gzBuf)
	zeros2MiB := make([]byte, 2*1024*1024)
	if _, err := gzw.Write(zeros2MiB); err != nil {
		panic(err)
	}
	if err := gzw.Close(); err != nil {
		panic(err)
	}
	compressed := gzBuf.Bytes()
	sharedGzip2MBFrame = make([]byte, 5+len(compressed))
	sharedGzip2MBFrame[0] = 1
	binary.BigEndian.PutUint32(sharedGzip2MBFrame[1:5], uint32(len(compressed)))
	copy(sharedGzip2MBFrame[5:], compressed)
}

type certBundle struct {
	rootDER      []byte
	altRootDER   []byte
	validTLS     tls.Certificate
	validRSATLS  tls.Certificate
	expiredTLS   tls.Certificate
	wrongHostTLS tls.Certificate
	aiaCanaryTLS tls.Certificate
}

func generateCertBundle(aiaURL string) certBundle {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Firestore Test Root CA"},
		NotBefore:             time.Now().Add(-24 * time.Hour),
		NotAfter:              time.Now().Add(48 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		IsCA:                  true,
		BasicConstraintsValid: true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		panic(err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		panic(err)
	}

	makeLeaf := func(serial int64, dns []string, ips []net.IP, notBefore, notAfter time.Time, aia []string) tls.Certificate {
		leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			panic(err)
		}
		leafTmpl := &x509.Certificate{
			SerialNumber:          big.NewInt(serial),
			Subject:               pkix.Name{CommonName: dns[0]},
			NotBefore:             notBefore,
			NotAfter:              notAfter,
			KeyUsage:              x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
			ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
			DNSNames:              dns,
			IPAddresses:           ips,
			IssuingCertificateURL: aia,
		}
		leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, caCert, &leafKey.PublicKey, caKey)
		if err != nil {
			panic(err)
		}
		leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})
		keyBytes, _ := x509.MarshalECPrivateKey(leafKey)
		keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyBytes})
		cert, err := tls.X509KeyPair(leafPEM, keyPEM)
		if err != nil {
			panic(err)
		}
		return cert
	}

	now := time.Now()
	localIPs := []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")}

	// Independent second Root CA (never signs validTLS) for testing TLS resumption isolation.
	altCAKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		panic(err)
	}
	altCATmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(100),
		Subject:               pkix.Name{CommonName: "Firestore Alternate Unrelated Root CA"},
		NotBefore:             now.Add(-24 * time.Hour),
		NotAfter:              now.Add(48 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		IsCA:                  true,
		BasicConstraintsValid: true,
	}
	altRootDER, err := x509.CreateCertificate(rand.Reader, altCATmpl, altCATmpl, &altCAKey.PublicKey, altCAKey)
	if err != nil {
		panic(err)
	}

	// RSA-2048 leaf signed by primary CA so Go can negotiate static RSA key-exchange TLS 1.2 suites.
	rsaLeafKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		panic(err)
	}
	rsaLeafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(7),
		Subject:      pkix.Name{CommonName: "localhost"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames:     []string{"localhost"},
		IPAddresses:  localIPs,
	}
	rsaLeafDER, err := x509.CreateCertificate(rand.Reader, rsaLeafTmpl, caCert, &rsaLeafKey.PublicKey, caKey)
	if err != nil {
		panic(err)
	}
	rsaLeafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rsaLeafDER})
	rsaKeyPEM := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(rsaLeafKey)})
	validRSATLS, err := tls.X509KeyPair(rsaLeafPEM, rsaKeyPEM)
	if err != nil {
		panic(err)
	}

	return certBundle{
		rootDER:      caDER,
		altRootDER:   altRootDER,
		validTLS:     makeLeaf(2, []string{"localhost"}, localIPs, now.Add(-time.Hour), now.Add(24*time.Hour), nil),
		validRSATLS:  validRSATLS,
		expiredTLS:   makeLeaf(3, []string{"localhost"}, localIPs, now.Add(-48*time.Hour), now.Add(-24*time.Hour), nil),
		wrongHostTLS: makeLeaf(4, []string{"evil.example.com"}, nil, now.Add(-time.Hour), now.Add(24*time.Hour), nil),
		// Signed by a different untrusted intermediate CA that points AIA to a local canary trap.
		aiaCanaryTLS: func() tls.Certificate {
			interKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
			interTmpl := &x509.Certificate{
				SerialNumber:          big.NewInt(5),
				Subject:               pkix.Name{CommonName: "Missing Intermediate CA"},
				NotBefore:             now.Add(-time.Hour),
				NotAfter:              now.Add(24 * time.Hour),
				KeyUsage:              x509.KeyUsageCertSign,
				IsCA:                  true,
				BasicConstraintsValid: true,
			}
			interDER, _ := x509.CreateCertificate(rand.Reader, interTmpl, caCert, &interKey.PublicKey, caKey)
			interCert, _ := x509.ParseCertificate(interDER)
			leafKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
			leafTmpl := &x509.Certificate{
				SerialNumber:          big.NewInt(6),
				Subject:               pkix.Name{CommonName: "localhost"},
				NotBefore:             now.Add(-time.Hour),
				NotAfter:              now.Add(24 * time.Hour),
				KeyUsage:              x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
				ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
				DNSNames:              []string{"localhost"},
				IPAddresses:           localIPs,
				IssuingCertificateURL: []string{aiaURL},
			}
			// Intentionally omit intermediate from presented chain so SecTrust would try AIA if network fetch is allowed!
			leafDER, _ := x509.CreateCertificate(rand.Reader, leafTmpl, interCert, &leafKey.PublicKey, interKey)
			leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER})
			keyBytes, _ := x509.MarshalECPrivateKey(leafKey)
			keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyBytes})
			cert, _ := tls.X509KeyPair(leafPEM, keyPEM)
			return cert
		}(),
	}
}

func grpcFrame(payload []byte) []byte {
	buf := make([]byte, 5+len(payload))
	buf[0] = 0
	binary.BigEndian.PutUint32(buf[1:5], uint32(len(payload)))
	copy(buf[5:], payload)
	return buf
}

func setConnIDHeader(w http.ResponseWriter, r *http.Request) {
	if id, ok := r.Context().Value(connIDKey{}).(int64); ok {
		w.Header().Set("x-conn-id", strconv.FormatInt(id, 10))
	}
}

func makeHandler(goawaySrv **http.Server, mountGoaway bool) http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("/burst5000", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for i := 0; i < 5000; i++ {
			if _, err := w.Write(sharedOneKBFrame); err != nil {
				return
			}
			if (i+1)%100 == 0 && flusher != nil {
				flusher.Flush()
			}
		}
		if flusher != nil {
			flusher.Flush()
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/big17mb", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("x-payload-sha256", sharedBigSHA256)
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		var hdr [5]byte
		hdr[0] = 0
		binary.BigEndian.PutUint32(hdr[1:5], uint32(len(sharedBigPayload)))
		_, _ = w.Write(hdr[:])
		for off := 0; off < len(sharedBigPayload); off += 65536 {
			end := off + 65536
			if end > len(sharedBigPayload) {
				end = len(sharedBigPayload)
			}
			if _, err := w.Write(sharedBigPayload[off:end]); err != nil {
				return
			}
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/trailers1mb-multi", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.Header().Add("Trailer", "grpc-message")
		for i := 0; i < 16; i++ {
			w.Header().Add("Trailer", fmt.Sprintf("x-debug-chunk-%02d", i))
		}
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		_, _ = w.Write(grpcFrame([]byte("before-1mb-multi-trailer")))
		if flusher != nil {
			flusher.Flush()
		}
		w.Header().Set("grpc-status", "3")
		w.Header().Set("grpc-message", "Index%20required")
		chunk := strings.Repeat("C", 60*1024)
		for i := 0; i < 16; i++ {
			w.Header().Set(fmt.Sprintf("x-debug-chunk-%02d", i), chunk)
		}
	})

	mux.HandleFunc("/trailers1mb", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.Header().Add("Trailer", "grpc-message")
		w.Header().Add("Trailer", "grpc-status-details-bin")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		_, _ = w.Write(grpcFrame([]byte("before-1mb-trailer")))
		if flusher != nil {
			flusher.Flush()
		}
		w.Header().Set("grpc-status", "3")
		w.Header().Set("grpc-message", "Index%20required")
		w.Header().Set("grpc-status-details-bin", strings.Repeat("B", 960*1024))
	})

	mux.HandleFunc("/midstream-error", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.Header().Add("Trailer", "grpc-message")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		_, _ = w.Write(grpcFrame([]byte("frame-1")))
		if flusher != nil {
			flusher.Flush()
		}
		_, _ = w.Write(grpcFrame([]byte("frame-2")))
		if flusher != nil {
			flusher.Flush()
		}
		w.Header().Set("grpc-status", "16")
		w.Header().Set("grpc-message", "Token%20expired%20mid-stream")
	})

	mux.HandleFunc("/bidi-echo", func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Header.Get("Content-Type"), "application/grpc") {
			http.Error(w, "missing application/grpc", http.StatusBadRequest)
			return
		}
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		hdr := make([]byte, 5)
		for {
			if _, err := io.ReadFull(r.Body, hdr); err != nil {
				break
			}
			msgLen := binary.BigEndian.Uint32(hdr[1:5])
			payload := make([]byte, msgLen)
			if _, err := io.ReadFull(r.Body, payload); err != nil {
				break
			}
			_, _ = w.Write(grpcFrame(payload))
			if flusher != nil {
				flusher.Flush()
			}
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/unary-echo", func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Header.Get("Content-Type"), "application/grpc") {
			http.Error(w, "missing application/grpc", http.StatusBadRequest)
			return
		}
		setConnIDHeader(w, r)
		for _, h := range []string{"x-goog-request-params", "authorization", "x-firebase-appcheck", "x-custom-bin"} {
			if v := r.Header.Get(h); v != "" {
				w.Header().Set("x-echo-"+h, v)
			}
		}
		hdr := make([]byte, 5)
		if _, err := io.ReadFull(r.Body, hdr); err != nil {
			w.Header().Set("Content-Type", "application/grpc")
			w.Header().Set("grpc-status", "3")
			w.Header().Set("grpc-message", "Missing%20request%20frame")
			w.WriteHeader(http.StatusOK)
			return
		}
		msgLen := binary.BigEndian.Uint32(hdr[1:5])
		payload := make([]byte, msgLen)
		if _, err := io.ReadFull(r.Body, payload); err != nil {
			w.Header().Set("Content-Type", "application/grpc")
			w.Header().Set("grpc-status", "3")
			w.Header().Set("grpc-message", "Truncated%20request")
			w.WriteHeader(http.StatusOK)
			return
		}
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(grpcFrame(payload))
		w.Header().Set("grpc-status", "0")
	})

	// Returns grpc-status=0 intentionally: a client that fails to enforce maxHeaderListBytes
	// will decode OK instead of rejecting the >2 MiB header flood!
	mux.HandleFunc("/trailers-flood-2mb", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Add("Trailer", "grpc-status")
		for i := 0; i < 34; i++ {
			w.Header().Add("Trailer", fmt.Sprintf("x-flood-%02d", i))
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(grpcFrame([]byte("flood")))
		chunk := strings.Repeat("F", 60*1024)
		for i := 0; i < 34; i++ {
			w.Header().Set(fmt.Sprintf("x-flood-%02d", i), chunk)
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/trailers-only", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("grpc-status", "16")
		w.Header().Set("grpc-message", "Unauthenticated%20fast-fail")
		w.WriteHeader(http.StatusOK)
	})

	mux.HandleFunc("/http-429", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.WriteHeader(http.StatusTooManyRequests)
	})

	mux.HandleFunc("/http-503", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.WriteHeader(http.StatusServiceUnavailable)
	})

	mux.HandleFunc("/aia-hits", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("x-aia-hits", strconv.FormatInt(aiaCanaryHits.Load(), 10))
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(grpcFrame([]byte(strconv.FormatInt(aiaCanaryHits.Load(), 10))))
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/gzip-bomb-stream", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("grpc-encoding", "gzip")
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for i := 0; i < 20; i++ {
			if _, err := w.Write(sharedGzip2MBFrame); err != nil {
				return
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/gzip-unary-multi-bomb", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("grpc-encoding", "gzip")
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for i := 0; i < 3; i++ {
			if _, err := w.Write(sharedGzip2MBFrame); err != nil {
				return
			}
		}
		if flusher != nil {
			flusher.Flush()
		}
		w.Header().Set("grpc-status", "0")
	})

	mux.HandleFunc("/conn-telemetry", func(w http.ResponseWriter, r *http.Request) {
		setConnIDHeader(w, r)
		total := globalConnCounter.Load()
		active := activeConnCounter.Load()
		w.Header().Set("Content-Type", "application/grpc")
		w.Header().Set("x-total-conns", strconv.FormatInt(total, 10))
		w.Header().Set("x-active-conns", strconv.FormatInt(active, 10))
		w.Header().Add("Trailer", "grpc-status")
		w.WriteHeader(http.StatusOK)
		body := fmt.Sprintf("total=%d,active=%d", total, active)
		_, _ = w.Write(grpcFrame([]byte(body)))
		w.Header().Set("grpc-status", "0")
	})

	if mountGoaway {
		mux.HandleFunc("/goaway", func(w http.ResponseWriter, r *http.Request) {
			setConnIDHeader(w, r)
			w.Header().Set("Content-Type", "application/grpc")
			w.Header().Add("Trailer", "grpc-status")
			w.WriteHeader(http.StatusOK)
			flusher, _ := w.(http.Flusher)
			_, _ = w.Write(grpcFrame([]byte("before-goaway")))
			if flusher != nil {
				flusher.Flush()
			}
			srv := *goawaySrv
			go func() {
				time.Sleep(20 * time.Millisecond)
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				_ = srv.Shutdown(ctx)
			}()
			time.Sleep(100 * time.Millisecond)
			_, _ = w.Write(grpcFrame([]byte("after-goaway-drained")))
			if flusher != nil {
				flusher.Flush()
			}
			w.Header().Set("grpc-status", "0")
		})
	}

	return mux
}

// singleConnListener hands a single accepted net.Conn to a dedicated http.Server so
// Shutdown() sends GOAWAY on that connection without ever closing the outer TCP listener!
type singleConnListener struct {
	ch   chan net.Conn
	addr net.Addr
}

func newSingleConnListener(c net.Conn) *singleConnListener {
	ch := make(chan net.Conn, 1)
	ch <- c
	return &singleConnListener{ch: ch, addr: c.LocalAddr()}
}

func (l *singleConnListener) Accept() (net.Conn, error) {
	c, ok := <-l.ch
	if !ok {
		return nil, net.ErrClosed
	}
	return c, nil
}

func (l *singleConnListener) Close() error {
	defer func() { _ = recover() }()
	close(l.ch)
	return nil
}

func (l *singleConnListener) Addr() net.Addr { return l.addr }

// --- Raw HTTP/2 Frame Fault Listener (zero external Go dependencies) ---
const (
	h2FrameData         = 0x0
	h2FrameHeaders      = 0x1
	h2FrameRstStream    = 0x3
	h2FrameSettings     = 0x4
	h2FramePushPromise  = 0x5
	h2FramePing         = 0x6
	h2FrameGoaway       = 0x7
	h2FrameWindowUpdate = 0x8
	h2FrameContinuation = 0x9

	h2FlagAck        = 0x1
	h2FlagEndStream  = 0x1
	h2FlagEndHeaders = 0x4
)

func writeH2Frame(w io.Writer, frameType, flags byte, streamID uint32, payload []byte) error {
	var hdr [9]byte
	n := len(payload)
	hdr[0] = byte(n >> 16)
	hdr[1] = byte(n >> 8)
	hdr[2] = byte(n)
	hdr[3] = frameType
	hdr[4] = flags
	binary.BigEndian.PutUint32(hdr[5:9], streamID&0x7fffffff)
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		_, err := w.Write(payload)
		return err
	}
	return nil
}

func readH2Frame(r io.Reader) (frameType, flags byte, streamID uint32, payload []byte, err error) {
	var hdr [9]byte
	if _, err = io.ReadFull(r, hdr[:]); err != nil {
		return
	}
	length := int(hdr[0])<<16 | int(hdr[1])<<8 | int(hdr[2])
	frameType = hdr[3]
	flags = hdr[4]
	streamID = binary.BigEndian.Uint32(hdr[5:9]) & 0x7fffffff
	if length > 0 {
		payload = make([]byte, length)
		if _, err = io.ReadFull(r, payload); err != nil {
			return
		}
	}
	return
}

func encodeLiteralHeader(name, value string) []byte {
	var out []byte
	out = append(out, 0x00) // Literal Header Field without Indexing - New Name
	out = append(out, byte(len(name)))
	out = append(out, name...)
	out = append(out, byte(len(value)))
	out = append(out, value...)
	return out
}

func writeRawGRPCUnaryOK(w io.Writer, streamID uint32, extraHeaders [][2]string, payload []byte) error {
	var out bytes.Buffer
	var hbuf bytes.Buffer
	hbuf.WriteByte(0x88) // :status 200
	hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
	for _, kv := range extraHeaders {
		hbuf.Write(encodeLiteralHeader(kv[0], kv[1]))
	}
	_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
	_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame(payload))
	var tbuf bytes.Buffer
	tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
	_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
	_, err := w.Write(out.Bytes())
	return err
}

func handleRawH2Conn(c net.Conn) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))

	preface := make([]byte, 24)
	if _, err := io.ReadFull(c, preface); err != nil {
		return
	}
	if string(preface) != "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" {
		return
	}

	// Send SETTINGS with tight INITIAL_WINDOW_SIZE=16384 and MAX_FRAME_SIZE=16384
	var settingsPayload [12]byte
	binary.BigEndian.PutUint16(settingsPayload[0:2], 0x4) // SETTINGS_INITIAL_WINDOW_SIZE
	binary.BigEndian.PutUint32(settingsPayload[2:6], 16384)
	binary.BigEndian.PutUint16(settingsPayload[6:8], 0x5) // SETTINGS_MAX_FRAME_SIZE
	binary.BigEndian.PutUint32(settingsPayload[8:12], 16384)
	_ = writeH2Frame(c, h2FrameSettings, 0, 0, settingsPayload[:])

	// Send server-initiated PING to verify client responds with PING ACK.
	pingNonce := []byte("FSPING01")
	_ = writeH2Frame(c, h2FramePing, 0, 0, pingNonce)

	gotPingAck := false
	var streamID uint32
	mode := ""
	var rxData bytes.Buffer
	var unackedWindow uint32

	for {
		ft, fl, sid, payload, err := readH2Frame(c)
		if err != nil {
			return
		}
		switch ft {
		case h2FrameSettings:
			if fl&h2FlagAck == 0 {
				_ = writeH2Frame(c, h2FrameSettings, h2FlagAck, 0, nil)
			}
		case h2FramePing:
			if fl&h2FlagAck != 0 && bytes.Equal(payload, pingNonce) {
				gotPingAck = true
				if mode == "ping" && streamID != 0 {
					_ = writeRawGRPCUnaryOK(c, streamID, [][2]string{{"x-raw-ping-ack", "1"}}, []byte("pong"))
					mode = ""
					streamID = 0
				}
			} else if fl&h2FlagAck == 0 {
				_ = writeH2Frame(c, h2FramePing, h2FlagAck, 0, payload)
			}
		case h2FrameHeaders:
			streamID = sid
			switch {
			case bytes.Contains(payload, []byte("/raw-ping")):
				mode = "ping"
				if gotPingAck {
					_ = writeRawGRPCUnaryOK(c, streamID, [][2]string{{"x-raw-ping-ack", "1"}}, []byte("pong"))
					mode = ""
					streamID = 0
				}
			case bytes.Contains(payload, []byte("/raw-rst-stream")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				var rst [4]byte
				binary.BigEndian.PutUint32(rst[:], 0x2) // INTERNAL_ERROR
				_ = writeH2Frame(c, h2FrameRstStream, 0, streamID, rst[:])
				// Keep the HTTP/2 connection open so TCP FIN/RST does not race RST_STREAM.
			case bytes.Contains(payload, []byte("/raw-rst-inadequate-security")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				var rst [4]byte
				binary.BigEndian.PutUint32(rst[:], 0xc) // INADEQUATE_SECURITY
				_ = writeH2Frame(c, h2FrameRstStream, 0, streamID, rst[:])
				// Keep the HTTP/2 connection open so TCP FIN/RST does not race RST_STREAM.
			case bytes.Contains(payload, []byte("/raw-enhance-your-calm")):
				var goaway bytes.Buffer
				var fixed [8]byte
				binary.BigEndian.PutUint32(fixed[0:4], 0)
				binary.BigEndian.PutUint32(fixed[4:8], 0xb) // ENHANCE_YOUR_CALM
				goaway.Write(fixed[:])
				goaway.WriteString("too_many_pings")
				_ = writeH2Frame(c, h2FrameGoaway, 0, 0, goaway.Bytes())
				time.Sleep(50 * time.Millisecond)
				return
			case bytes.Contains(payload, []byte("/raw-flow-control-256k")):
				mode = "flow"
			case bytes.Contains(payload, []byte("/raw-truncated-grpc-ok")):
				var out bytes.Buffer
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				// 5-byte gRPC header declaring 10 bytes followed by only 3 bytes.
				trunc := []byte{0, 0, 0, 0, 10, 'a', 'b', 'c'}
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, trunc)
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				_, _ = c.Write(out.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-interim-100")):
				var out bytes.Buffer
				var h100 bytes.Buffer
				h100.Write(encodeLiteralHeader(":status", "100"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, h100.Bytes())
				var h200 bytes.Buffer
				h200.WriteByte(0x88)
				h200.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, h200.Bytes())
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame([]byte("after-100")))
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				_, _ = c.Write(out.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-uppercase-header")):
				_ = writeRawGRPCUnaryOK(c, streamID, [][2]string{{"X-Bad-Upper", "1"}}, []byte("upper"))
				return
			case bytes.Contains(payload, []byte("/raw-missing-status")):
				var out bytes.Buffer
				var hbuf bytes.Buffer
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame([]byte("no-status")))
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				_, _ = c.Write(out.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-bad-content-type")):
				var out bytes.Buffer
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "text/html"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame([]byte("<html>portal</html>")))
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				_, _ = c.Write(out.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-unknown-grpc-status")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				hbuf.Write(encodeLiteralHeader("grpc-status", "99"))
				hbuf.Write(encodeLiteralHeader("grpc-message", "Custom%20Unknown"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, hbuf.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-multi-message-unary")):
				var out bytes.Buffer
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame([]byte("msg-1")))
				_ = writeH2Frame(&out, h2FrameData, 0, streamID, grpcFrame([]byte("msg-2")))
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(&out, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				_, _ = c.Write(out.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-zero-message-unary")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				hbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, hbuf.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-push-promise")):
				var pp bytes.Buffer
				var promised [4]byte
				binary.BigEndian.PutUint32(promised[:], 2)
				pp.Write(promised[:])
				pp.WriteByte(0x82) // :method GET
				_ = writeH2Frame(c, h2FramePushPromise, h2FlagEndHeaders, streamID, pp.Bytes())
				_ = writeRawGRPCUnaryOK(c, streamID, nil, []byte("pushed"))
				return
			case bytes.Contains(payload, []byte("/raw-oversized-frame")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				oversized := make([]byte, 16385) // Exceeds advertised 16384 MAX_FRAME_SIZE
				binary.BigEndian.PutUint32(oversized[1:5], uint32(len(oversized)-5))
				_ = writeH2Frame(c, h2FrameData, 0, streamID, oversized)
				var tbuf bytes.Buffer
				tbuf.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, tbuf.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-interleaved-continuation")):
				var part1 bytes.Buffer
				part1.WriteByte(0x88)
				_ = writeH2Frame(c, h2FrameHeaders, 0, streamID, part1.Bytes())
				_ = writeH2Frame(c, h2FramePing, 0, 0, []byte("INTRLEAV"))
				var part2 bytes.Buffer
				part2.Write(encodeLiteralHeader("content-type", "application/grpc"))
				part2.Write(encodeLiteralHeader("grpc-status", "0"))
				_ = writeH2Frame(c, h2FrameContinuation, h2FlagEndHeaders|h2FlagEndStream, streamID, part2.Bytes())
				return
			case bytes.Contains(payload, []byte("/raw-settings-max-frame-overflow")):
				var badSet [6]byte
				binary.BigEndian.PutUint16(badSet[0:2], 0x5)        // MAX_FRAME_SIZE
				binary.BigEndian.PutUint32(badSet[2:6], 0x02000000) // Exceeds 2^24 - 1
				_ = writeH2Frame(c, h2FrameSettings, 0, 0, badSet[:])
				_ = writeRawGRPCUnaryOK(c, streamID, nil, []byte("ok"))
				return
			case bytes.Contains(payload, []byte("/raw-window-update-zero")):
				var zero [4]byte
				_ = writeH2Frame(c, h2FrameWindowUpdate, 0, 0, zero[:])
				_ = writeRawGRPCUnaryOK(c, streamID, nil, []byte("ok"))
				return
			case bytes.Contains(payload, []byte("/raw-window-update-overflow")):
				var maxInc [4]byte
				binary.BigEndian.PutUint32(maxInc[:], 0x7fffffff)
				_ = writeH2Frame(c, h2FrameWindowUpdate, 0, 0, maxInc[:])
				_ = writeRawGRPCUnaryOK(c, streamID, nil, []byte("ok"))
				return
			case bytes.Contains(payload, []byte("/raw-goaway-hold")):
				var hbuf bytes.Buffer
				hbuf.WriteByte(0x88)
				hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
				_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders, streamID, hbuf.Bytes())
				var fixed [8]byte
				binary.BigEndian.PutUint32(fixed[0:4], streamID)
				binary.BigEndian.PutUint32(fixed[4:8], 0) // NO_ERROR
				_ = writeH2Frame(c, h2FrameGoaway, 0, 0, fixed[:])
				mode = "hold"
			}
		case h2FrameData:
			if mode == "flow" && sid == streamID {
				rxData.Write(payload)
				unackedWindow += uint32(len(payload))
				if unackedWindow >= 8192 {
					var inc [4]byte
					binary.BigEndian.PutUint32(inc[:], unackedWindow)
					_ = writeH2Frame(c, h2FrameWindowUpdate, 0, 0, inc[:])
					_ = writeH2Frame(c, h2FrameWindowUpdate, 0, streamID, inc[:])
					unackedWindow = 0
				}
				if fl&h2FlagEndStream != 0 {
					status := "0"
					msg := ""
					// Expect 5-byte gRPC header + 256 KiB payload
					raw := rxData.Bytes()
					if len(raw) != 5+256*1024 {
						status = "3"
						msg = fmt.Sprintf("expected%%20%d%%20got%%20%d", 5+256*1024, len(raw))
					}
					if status == "0" {
						_ = writeRawGRPCUnaryOK(c, streamID, nil, []byte("ok"))
					} else {
						var hbuf bytes.Buffer
						hbuf.WriteByte(0x88)
						hbuf.Write(encodeLiteralHeader("content-type", "application/grpc"))
						hbuf.Write(encodeLiteralHeader("grpc-status", status))
						hbuf.Write(encodeLiteralHeader("grpc-message", msg))
						_ = writeH2Frame(c, h2FrameHeaders, h2FlagEndHeaders|h2FlagEndStream, streamID, hbuf.Bytes())
					}
					return
				}
			}
		}
	}
}

func makeServer(handler http.Handler, protos *http.Protocols, tlsCfg *tls.Config) *http.Server {
	return &http.Server{
		Handler:   handler,
		Protocols: protos,
		TLSConfig: tlsCfg,
		ConnContext: func(ctx context.Context, _ net.Conn) context.Context {
			id := globalConnCounter.Add(1)
			return context.WithValue(ctx, connIDKey{}, id)
		},
		ConnState: func(_ net.Conn, state http.ConnState) {
			switch state {
			case http.StateNew:
				activeConnCounter.Add(1)
			case http.StateClosed, http.StateHijacked:
				activeConnCounter.Add(-1)
			}
		},
	}
}

func main() {
	initSharedPayloads()
	certPath := os.Args[1]
	portFile := os.Args[2]

	// Blackhole AIA canary HTTP server: records any AIA fetch attempt and stalls briefly.
	aiaLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	aiaURL := fmt.Sprintf("http://%s/intermediate.cer", aiaLn.Addr().String())
	go func() {
		srv := &http.Server{
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				aiaCanaryHits.Add(1)
				time.Sleep(2 * time.Second)
				w.WriteHeader(http.StatusNotFound)
			}),
		}
		_ = srv.Serve(aiaLn)
	}()

	certs := generateCertBundle(aiaURL)
	if err := os.WriteFile(certPath, certs.rootDER, 0644); err != nil {
		panic(err)
	}

	pTLS := new(http.Protocols)
	pTLS.SetHTTP2(true)
	pTLS.SetHTTP1(false)

	// 1. Main TLS 1.3 h2 server
	tlsLn, _ := net.Listen("tcp", "127.0.0.1:0")
	var tlsSrv *http.Server
	tlsSrv = makeServer(makeHandler(&tlsSrv, false), pTLS, &tls.Config{
		Certificates: []tls.Certificate{certs.validTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS13,
	})

	// 2. Dedicated GOAWAY server: keeps TCP listener open forever (zero ECONNREFUSED rebind race!)
	goawayLn, _ := net.Listen("tcp", "127.0.0.1:0")
	go func() {
		for {
			conn, err := goawayLn.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				var perConnSrv *http.Server
				perConnSrv = makeServer(makeHandler(&perConnSrv, true), pTLS, &tls.Config{
					Certificates: []tls.Certificate{certs.validTLS},
					NextProtos:   []string{"h2"},
					MinVersion:   tls.VersionTLS13,
				})
				_ = perConnSrv.ServeTLS(newSingleConnListener(c), "", "")
			}(conn)
		}
	}()

	// 3. TLS HTTP/1.1-only server (ALPN downgrade test)
	h1Ln, _ := net.Listen("tcp", "127.0.0.1:0")
	pH1 := new(http.Protocols)
	pH1.SetHTTP1(true)
	pH1.SetHTTP2(false)
	var h1Srv *http.Server
	h1Srv = makeServer(makeHandler(&h1Srv, false), pH1, &tls.Config{
		Certificates: []tls.Certificate{certs.validTLS},
		NextProtos:   []string{"http/1.1"},
	})

	// 4. Negative TLS servers: expired leaf, wrong SAN hostname, and AIA canary cert
	expiredLn, _ := net.Listen("tcp", "127.0.0.1:0")
	var expiredSrv *http.Server
	expiredSrv = makeServer(makeHandler(&expiredSrv, false), pTLS, &tls.Config{
		Certificates: []tls.Certificate{certs.expiredTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS13,
	})

	wrongHostLn, _ := net.Listen("tcp", "127.0.0.1:0")
	var wrongHostSrv *http.Server
	wrongHostSrv = makeServer(makeHandler(&wrongHostSrv, false), pTLS, &tls.Config{
		Certificates: []tls.Certificate{certs.wrongHostTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS13,
	})

	aiaTLSLn, _ := net.Listen("tcp", "127.0.0.1:0")
	var aiaTLSSrv *http.Server
	aiaTLSSrv = makeServer(makeHandler(&aiaTLSSrv, false), pTLS, &tls.Config{
		Certificates: []tls.Certificate{certs.aiaCanaryTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS13,
	})

	// 4b. TLS downgrade & RFC 9113 §9.2.2 disallowed cipher-suite servers (FT-03).
	// Use raw tls.Server listeners (instead of net/http's HTTP/2 Server.ServeTLS) because Go's
	// net/http refuses to start an HTTP/2 server when CipherSuites lacks an RFC 9113 ECDHE-GCM
	// cipher suite. Serving raw TLS ensures Accept()+Handshake() runs and sends a real TLS alert
	// (or completes the weak handshake so the client's post-handshake guard is exercised).
	serveRawTLS := func(ln net.Listener, cfg *tls.Config) {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(raw net.Conn) {
				defer raw.Close()
				_ = raw.SetDeadline(time.Now().Add(5 * time.Second))
				tc := tls.Server(raw, cfg)
				if err := tc.Handshake(); err != nil {
					return
				}
				// If a client ever accepts a disallowed TLS config, send an empty HTTP/2 SETTINGS
				// frame and hold briefly so the client's post-handshake check (or test) fires.
				_, _ = tc.Write([]byte{0, 0, 0, 0x4, 0, 0, 0, 0, 0})
				var drain [64]byte
				_, _ = tc.Read(drain[:])
			}(c)
		}
	}

	tls11Ln, _ := net.Listen("tcp", "127.0.0.1:0")
	tls11Cfg := &tls.Config{
		Certificates: []tls.Certificate{certs.validTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS10,
		MaxVersion:   tls.VersionTLS11,
	}

	tls12RSALn, _ := net.Listen("tcp", "127.0.0.1:0")
	tls12RSACfg := &tls.Config{
		Certificates: []tls.Certificate{certs.validRSATLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS12,
		MaxVersion:   tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_RSA_WITH_AES_128_GCM_SHA256},
	}

	tls12CBCLn, _ := net.Listen("tcp", "127.0.0.1:0")
	tls12CBCCfg := &tls.Config{
		Certificates: []tls.Certificate{certs.validTLS},
		NextProtos:   []string{"h2"},
		MinVersion:   tls.VersionTLS12,
		MaxVersion:   tls.VersionTLS12,
		CipherSuites: []uint16{tls.TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA},
	}

	// 5. Cleartext h2c prior-knowledge server
	h2cLn, _ := net.Listen("tcp", "127.0.0.1:0")
	pH2C := new(http.Protocols)
	pH2C.SetHTTP1(false)
	pH2C.SetUnencryptedHTTP2(true)
	var h2cSrv *http.Server
	h2cSrv = makeServer(makeHandler(&h2cSrv, false), pH2C, nil)

	// 6. Raw HTTP/2 frame fault server (PING ACK, RST_STREAM, ENHANCE_YOUR_CALM, 16 KiB flow control, audit faults)
	rawH2Ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go func() {
		for {
			c, err := rawH2Ln.Accept()
			if err != nil {
				return
			}
			go handleRawH2Conn(c)
		}
	}()

	// 7. Non-HTTP/2 plain HTTP/1.1 listener (verifies client rejects non-SETTINGS server preface)
	rawNonH2Ln, _ := net.Listen("tcp", "127.0.0.1:0")
	go func() {
		for {
			c, err := rawNonH2Ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
				_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
				var drain [64]byte
				_, _ = conn.Read(drain[:])
			}(c)
		}
	}()

	// 8. Optional IPv6 loopback ([::1]) h2c and TLS h2 listeners
	h2cIPv6Port := 0
	if h2cIPv6Ln, err := net.Listen("tcp6", "[::1]:0"); err == nil {
		h2cIPv6Port = h2cIPv6Ln.Addr().(*net.TCPAddr).Port
		var h2cIPv6Srv *http.Server
		h2cIPv6Srv = makeServer(makeHandler(&h2cIPv6Srv, false), pH2C, nil)
		go h2cIPv6Srv.Serve(h2cIPv6Ln)
	}
	tlsIPv6Port := 0
	if tlsIPv6Ln, err := net.Listen("tcp6", "[::1]:0"); err == nil {
		tlsIPv6Port = tlsIPv6Ln.Addr().(*net.TCPAddr).Port
		var tlsIPv6Srv *http.Server
		tlsIPv6Srv = makeServer(makeHandler(&tlsIPv6Srv, false), pTLS, &tls.Config{
			Certificates: []tls.Certificate{certs.validTLS},
			NextProtos:   []string{"h2"},
			MinVersion:   tls.VersionTLS13,
		})
		go tlsIPv6Srv.ServeTLS(tlsIPv6Ln, "", "")
	}

	go tlsSrv.ServeTLS(tlsLn, "", "")
	go h1Srv.ServeTLS(h1Ln, "", "")
	go expiredSrv.ServeTLS(expiredLn, "", "")
	go wrongHostSrv.ServeTLS(wrongHostLn, "", "")
	go aiaTLSSrv.ServeTLS(aiaTLSLn, "", "")
	go serveRawTLS(tls11Ln, tls11Cfg)
	go serveRawTLS(tls12RSALn, tls12RSACfg)
	go serveRawTLS(tls12CBCLn, tls12CBCCfg)

	// Atomic write of ports.env AFTER all listeners are bound & serving!
	ports := fmt.Sprintf(
		"TLS_H2_PORT=%d\nGOAWAY_PORT=%d\nTLS_H1_PORT=%d\nTLS_EXPIRED_PORT=%d\nTLS_WRONG_HOST_PORT=%d\nTLS_AIA_CANARY_PORT=%d\nTLS_V11_PORT=%d\nTLS12_RSA_NON_PFS_PORT=%d\nTLS12_CBC_PORT=%d\nH2C_PORT=%d\nRAW_H2_PORT=%d\nRAW_NON_H2_PORT=%d\nH2C_IPV6_PORT=%d\nTLS_H2_IPV6_PORT=%d\nALT_ROOT_DER_HEX=%s\nBIG17MB_SHA256=%s\n",
		tlsLn.Addr().(*net.TCPAddr).Port,
		goawayLn.Addr().(*net.TCPAddr).Port,
		h1Ln.Addr().(*net.TCPAddr).Port,
		expiredLn.Addr().(*net.TCPAddr).Port,
		wrongHostLn.Addr().(*net.TCPAddr).Port,
		aiaTLSLn.Addr().(*net.TCPAddr).Port,
		tls11Ln.Addr().(*net.TCPAddr).Port,
		tls12RSALn.Addr().(*net.TCPAddr).Port,
		tls12CBCLn.Addr().(*net.TCPAddr).Port,
		h2cLn.Addr().(*net.TCPAddr).Port,
		rawH2Ln.Addr().(*net.TCPAddr).Port,
		rawNonH2Ln.Addr().(*net.TCPAddr).Port,
		h2cIPv6Port,
		tlsIPv6Port,
		hex.EncodeToString(certs.altRootDER),
		sharedBigSHA256,
	)
	tmpPorts := portFile + ".tmp"
	if err := os.WriteFile(tmpPorts, []byte(ports), 0644); err != nil {
		panic(err)
	}
	if err := os.Rename(tmpPorts, portFile); err != nil {
		panic(err)
	}

	_ = h2cSrv.Serve(h2cLn)
}
