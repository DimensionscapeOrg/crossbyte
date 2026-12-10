// The quic-go end of the QUIC interoperability check; see ../run.js.
//
//	quic-go-peer server -cert c.pem -key k.pem [-retry] [-v2] [-alpn name]
//	quic-go-peer client -addr host:port -ca ca.pem -case name [-v2] [-alpn name] [-name host]
//
// Both ends speak the same small protocol. A bidirectional stream starts with
// a command byte:
//
//	E  everything after it is sent back
//	B  eight decimal digits follow: that many bytes are sent
//	R  the server resets its half with code 99
//	S  the server asks the client to stop sending, with code 88
//
// A unidirectional stream is answered with one carrying the same bytes, a
// datagram with the same datagram.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/quic-go/quic-go"
)

func main() {
	if len(os.Args) < 2 {
		fail(64, "usage: quic-go-peer server|client ...")
	}
	flags := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	cert := flags.String("cert", "", "certificate chain, PEM")
	key := flags.String("key", "", "private key, PEM")
	ca := flags.String("ca", "", "roots, PEM")
	addr := flags.String("addr", "", "server address")
	name := flags.String("case", "echo", "the case to run")
	alpn := flags.String("alpn", "cb-interop", "application protocol")
	host := flags.String("name", "localhost", "server name")
	retry := flags.Bool("retry", false, "make every client Retry")
	v2 := flags.Bool("v2", false, "QUIC version 2 only")
	curve := flags.String("curve", "", "the one key exchange group to accept: p384")
	port := flags.Int("port", 0, "the port to listen on")
	resetKey := flags.String("reset-key", "", "stateless reset key, hex")
	flags.Parse(os.Args[2:])

	config := &quic.Config{
		EnableDatagrams:       true,
		MaxIdleTimeout:        20 * time.Second,
		MaxIncomingStreams:    200,
		MaxIncomingUniStreams: 50,
	}
	if *v2 {
		config.Versions = []quic.Version{quic.Version2}
	}
	switch os.Args[1] {
	case "server":
		server(*cert, *key, *alpn, *retry, *curve, *port, *resetKey, config)
	case "client":
		client(*addr, *ca, *host, *alpn, *name, config)
	case "h3server":
		h3server(*cert, *key, *port, config)
	case "h3client":
		h3client(*addr, *ca, *name, config)
	default:
		fail(64, "server or client")
	}
}

func fail(code int, format string, args ...any) {
	fmt.Printf("FAILED "+format+"\n", args...)
	os.Exit(code)
}

// ------------------------------------------------------------------ server

func server(cert, key, alpn string, retry bool, curve string, port int, resetKey string, config *quic.Config) {
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		fail(65, "certificate: %v", err)
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		fail(65, "listen: %v", err)
	}
	transport := &quic.Transport{Conn: udp, VerifySourceAddress: func(net.Addr) bool { return retry }}
	if resetKey != "" {
		var key quic.StatelessResetKey
		hex.Decode(key[:], []byte(resetKey))
		transport.StatelessResetKey = &key
	}
	tlsConfig := &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{alpn}}
	if curve == "p384" {
		tlsConfig.CurvePreferences = []tls.CurveID{tls.CurveP384}
	}
	listener, err := transport.Listen(tlsConfig, config)
	if err != nil {
		fail(65, "listen: %v", err)
	}
	fmt.Printf("PORT %d\n", udp.LocalAddr().(*net.UDPAddr).Port)
	for {
		conn, err := listener.Accept(context.Background())
		if err != nil {
			fail(66, "accept: %v", err)
		}
		fmt.Printf("ACCEPTED version %x\n", uint32(conn.ConnectionState().Version))
		go serve(conn)
	}
}

func serve(conn *quic.Conn) {
	ctx := conn.Context()
	go func() {
		for {
			d, err := conn.ReceiveDatagram(ctx)
			if err != nil {
				return
			}
			conn.SendDatagram(d)
		}
	}()
	go func() {
		for {
			s, err := conn.AcceptUniStream(ctx)
			if err != nil {
				return
			}
			go func() {
				data, err := io.ReadAll(s)
				if err != nil {
					fmt.Printf("UNI %v\n", err)
					return
				}
				out, err := conn.OpenUniStreamSync(ctx)
				if err != nil {
					return
				}
				out.Write(data)
				out.Close()
			}()
		}
	}()
	go func() {
		for {
			s, err := conn.AcceptStream(ctx)
			if err != nil {
				return
			}
			go serveStream(s)
		}
	}()
	<-ctx.Done()
	fmt.Printf("CLOSED %s from %s\n", describe(context.Cause(ctx)), conn.RemoteAddr())
}

func serveStream(s *quic.Stream) {
	command := make([]byte, 1)
	if _, err := io.ReadFull(s, command); err != nil {
		fmt.Printf("STREAM %s\n", describe(err))
		return
	}
	switch command[0] {
	case 'E':
		if _, err := io.Copy(s, s); err != nil {
			fmt.Printf("STREAM %s\n", describe(err))
			return
		}
		s.Close()
	case 'B':
		digits := make([]byte, 8)
		io.ReadFull(s, digits)
		n, _ := strconv.Atoi(string(digits))
		s.Write(pattern(n, 5))
		s.Close()
	case 'R':
		s.CancelWrite(99)
	case 'S':
		s.CancelRead(88)
		s.Close()
	}
}

// ------------------------------------------------------------------ client

func client(addr, ca, host, alpn, name string, config *quic.Config) {
	roots := x509.NewCertPool()
	pem, err := os.ReadFile(ca)
	if err != nil || !roots.AppendCertsFromPEM(pem) {
		fail(65, "roots: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	tlsConfig := &tls.Config{RootCAs: roots, ServerName: host, NextProtos: []string{alpn}}
	conn, err := dial(ctx, addr, name, tlsConfig, config)
	if name == "refused" {
		if err == nil {
			fail(1, "the connection was accepted")
		}
		fmt.Printf("REFUSED %s\n", describe(err))
		return
	}
	if err != nil {
		fail(1, "dial: %s", describe(err))
	}
	fmt.Printf("CONNECTED version %x\n", uint32(conn.ConnectionState().Version))
	if name == "await reset" {
		// The runner restarts the server; this keeps talking until told.
		for conn.Context().Err() == nil {
			// Large enough to be answered: quic-go resets nothing of 42
			// bytes or less, which could be a reset itself.
			conn.SendDatagram(make([]byte, 200))
			time.Sleep(100 * time.Millisecond)
		}
		var reset *quic.StatelessResetError
		if cause := context.Cause(conn.Context()); !errors.As(cause, &reset) {
			fail(1, "expected a stateless reset, got %s", describe(cause))
		}
		fmt.Println("OK")
		return
	}
	if err := run(ctx, conn, name); err != nil {
		fail(1, "%s: %s", name, describe(err))
	}
	conn.CloseWithError(42, "done")
	time.Sleep(100 * time.Millisecond)
	fmt.Println("OK")
}

// dial connects. DialAddr gives the client zero-length connection IDs, which
// is worth testing against and rules out migrating; a Transport gives it real
// ones.
func dial(ctx context.Context, addr, name string, tlsConfig *tls.Config, config *quic.Config) (*quic.Conn, error) {
	if name != "migrate" {
		return quic.DialAddr(ctx, addr, tlsConfig, config)
	}
	remote, err := net.ResolveUDPAddr("udp4", addr)
	if err != nil {
		return nil, err
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		return nil, err
	}
	return (&quic.Transport{Conn: udp}).Dial(ctx, remote, tlsConfig, config)
}

func run(ctx context.Context, conn *quic.Conn, name string) error {
	switch name {
	case "echo":
		return echo(ctx, conn, 1000)
	case "upload":
		return echo(ctx, conn, 3000000)
	case "download":
		s, err := conn.OpenStreamSync(ctx)
		if err != nil {
			return err
		}
		fmt.Fprintf(s, "B%08d", 5000000)
		s.Close()
		got, err := io.ReadAll(s)
		if err != nil {
			return err
		}
		if !bytes.Equal(got, pattern(5000000, 5)) {
			return fmt.Errorf("%d bytes, not the ones sent", len(got))
		}
		return nil
	case "streams":
		var group sync.WaitGroup
		failures := make(chan error, 50)
		for i := 0; i < 50; i++ {
			group.Add(1)
			go func() {
				defer group.Done()
				if err := echo(ctx, conn, 20000); err != nil {
					failures <- err
				}
			}()
		}
		group.Wait()
		close(failures)
		return <-failures
	case "uni":
		s, err := conn.OpenUniStreamSync(ctx)
		if err != nil {
			return err
		}
		s.Write(pattern(30000, 2))
		s.Close()
		back, err := conn.AcceptUniStream(ctx)
		if err != nil {
			return err
		}
		got, err := io.ReadAll(back)
		if err != nil {
			return err
		}
		if !bytes.Equal(got, pattern(30000, 2)) {
			return fmt.Errorf("%d bytes back", len(got))
		}
		return nil
	case "datagram":
		for i := 0; i < 20; i++ {
			if err := conn.SendDatagram([]byte("datagram " + strconv.Itoa(i))); err != nil {
				return err
			}
			got, err := conn.ReceiveDatagram(ctx)
			if err != nil {
				return err
			}
			if string(got) != "datagram "+strconv.Itoa(i) {
				return fmt.Errorf("got %q", got)
			}
		}
		return nil
	case "reset":
		s, err := conn.OpenStreamSync(ctx)
		if err != nil {
			return err
		}
		s.Write([]byte("R"))
		_, err = io.ReadAll(s)
		var reset *quic.StreamError
		if !errors.As(err, &reset) || reset.ErrorCode != 99 || !reset.Remote {
			return fmt.Errorf("expected a reset with 99, got %v", err)
		}
		// And the other half: told to stop, a write fails with the code.
		s, err = conn.OpenStreamSync(ctx)
		if err != nil {
			return err
		}
		s.Write([]byte("S"))
		for i := 0; i < 200; i++ {
			if _, err = s.Write(make([]byte, 1000)); err != nil {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		if !errors.As(err, &reset) || reset.ErrorCode != 88 || !reset.Remote {
			return fmt.Errorf("expected a stop with 88, got %v", err)
		}
		return nil
	case "migrate":
		if err := echo(ctx, conn, 1000); err != nil {
			return err
		}
		udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			return err
		}
		path, err := conn.AddPath(&quic.Transport{Conn: udp})
		if err != nil {
			return err
		}
		if err := path.Probe(ctx); err != nil {
			return fmt.Errorf("probe: %w", err)
		}
		if err := path.Switch(); err != nil {
			return fmt.Errorf("switch: %w", err)
		}
		return echo(ctx, conn, 100000)
	}
	return errors.New("no such case")
}

func echo(ctx context.Context, conn *quic.Conn, size int) error {
	s, err := conn.OpenStreamSync(ctx)
	if err != nil {
		return err
	}
	data := pattern(size, 7)
	go func() {
		s.Write([]byte("E"))
		s.Write(data)
		s.Close()
	}()
	got, err := io.ReadAll(s)
	if err != nil {
		return err
	}
	if !bytes.Equal(got, data) {
		return fmt.Errorf("%d bytes back of %d", len(got), size)
	}
	return nil
}

func pattern(n, salt int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*31 + salt + i>>8)
	}
	return b
}

// describe says what ended a connection or stream, in a form the runner reads.
func describe(err error) string {
	var application *quic.ApplicationError
	var transport *quic.TransportError
	var stream *quic.StreamError
	switch {
	case errors.As(err, &application):
		return fmt.Sprintf("application %d %q remote=%v", uint64(application.ErrorCode), application.ErrorMessage, application.Remote)
	case errors.As(err, &transport):
		return fmt.Sprintf("transport 0x%x %q remote=%v", uint64(transport.ErrorCode), transport.ErrorMessage, transport.Remote)
	case errors.As(err, &stream):
		return fmt.Sprintf("stream %d remote=%v", uint64(stream.ErrorCode), stream.Remote)
	}
	return fmt.Sprintf("%T %v", err, err)
}
