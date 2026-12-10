// The quic-go end of the HTTP/3 check; see ../run.js.
//
//	quic-go-peer h3server -cert c.pem -key k.pem
//	quic-go-peer h3client -addr host:port -ca ca.pem -case name
//
// The server answers
//
//	/hello     what was asked, in x- fields, and a line of text
//	/echo      the request's body
//	/bytes/N   N bytes
//	/status/N  the status N
//	/pieces    five pieces, a moment apart
//	/fields    a hundred fields
//	/count     how many x-many- fields the request had
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
)

func h3server(cert, key string, port int, config *quic.Config) {
	pair, err := tls.LoadX509KeyPair(cert, key)
	if err != nil {
		fail(65, "certificate: %v", err)
	}
	udp, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port})
	if err != nil {
		fail(65, "listen: %v", err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/hello", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Method", r.Method)
		w.Header().Set("X-Query", r.URL.RawQuery)
		w.Header().Set("X-Field", r.Header.Get("X-Test"))
		w.Header().Set("X-Proto", r.Proto)
		io.WriteString(w, "hello\n")
	})
	mux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) {
		data, err := io.ReadAll(r.Body)
		if err != nil {
			fmt.Printf("ECHO %v\n", err)
			return
		}
		w.Write(data)
	})
	mux.HandleFunc("/bytes/", func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.Atoi(r.URL.Path[len("/bytes/"):])
		if _, err := w.Write(pattern(n, 5)); err != nil {
			fmt.Printf("GONE %v\n", err)
		}
	})
	mux.HandleFunc("/status/", func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.Atoi(r.URL.Path[len("/status/"):])
		w.WriteHeader(n)
	})
	mux.HandleFunc("/pieces", func(w http.ResponseWriter, r *http.Request) {
		for i := 0; i < 5; i++ {
			fmt.Fprintf(w, "piece %d\n", i)
			w.(http.Flusher).Flush()
			time.Sleep(30 * time.Millisecond)
		}
	})
	mux.HandleFunc("/fields", func(w http.ResponseWriter, r *http.Request) {
		for i := 0; i < 100; i++ {
			w.Header().Set(fmt.Sprintf("X-Many-%d", i), fmt.Sprintf("the value of field %d", i))
		}
	})
	mux.HandleFunc("/count", func(w http.ResponseWriter, r *http.Request) {
		n := 0
		for name := range r.Header {
			if strings.HasPrefix(name, "X-Many-") {
				n++
			}
		}
		fmt.Fprintf(w, "%d", n)
	})
	server := &http3.Server{
		Handler:    mux,
		TLSConfig:  http3.ConfigureTLSConfig(&tls.Config{Certificates: []tls.Certificate{pair}}),
		QUICConfig: config,
	}
	fmt.Printf("PORT %d\n", udp.LocalAddr().(*net.UDPAddr).Port)
	fail(66, "serve: %v", server.Serve(udp))
}

func h3client(addr, ca, name string, config *quic.Config) {
	roots := x509.NewCertPool()
	pem, err := os.ReadFile(ca)
	if err != nil || !roots.AppendCertsFromPEM(pem) {
		fail(65, "roots: %v", err)
	}
	transport := &http3.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: "localhost"}, QUICConfig: config}
	client := &http.Client{Transport: transport, Timeout: 30 * time.Second}
	if err := h3run(client, "https://"+addr, name); err != nil {
		fail(1, "%s: %v", name, err)
	}
	transport.Close()
	time.Sleep(100 * time.Millisecond)
	fmt.Println("OK")
}

func h3get(client *http.Client, url string) (*http.Response, []byte, error) {
	r, err := client.Get(url)
	if err != nil {
		return nil, nil, err
	}
	defer r.Body.Close()
	body, err := io.ReadAll(r.Body)
	return r, body, err
}

func h3echo(client *http.Client, base string, size int) error {
	data := pattern(size, 7)
	r, err := client.Post(base+"/echo", "application/octet-stream", bytes.NewReader(data))
	if err != nil {
		return err
	}
	defer r.Body.Close()
	back, err := io.ReadAll(r.Body)
	if err != nil {
		return err
	}
	if r.StatusCode != 200 || !bytes.Equal(back, data) {
		return fmt.Errorf("status %d and %d bytes back of %d", r.StatusCode, len(back), size)
	}
	return nil
}

func h3run(client *http.Client, base, name string) error {
	switch name {
	case "h3 get":
		request, _ := http.NewRequest("GET", base+"/hello?a=1&b=2", nil)
		request.Header.Set("X-Test", "from quic-go")
		r, err := client.Do(request)
		if err != nil {
			return err
		}
		defer r.Body.Close()
		body, _ := io.ReadAll(r.Body)
		got := strings.Join([]string{strconv.Itoa(r.StatusCode), r.Header.Get("X-Method"), r.Header.Get("X-Query"), r.Header.Get("X-Field"), r.Header.Get("X-Proto")}, " ")
		if !strings.HasPrefix(got, "200 GET a=1&b=2 from quic-go HTTP/3") || string(body) != "hello\n" {
			return fmt.Errorf("got %s", got)
		}
		return nil
	case "h3 head":
		r, err := client.Head(base + "/hello")
		if err != nil {
			return err
		}
		if r.StatusCode != 200 || r.ContentLength != 6 {
			return fmt.Errorf("status %d, length %d", r.StatusCode, r.ContentLength)
		}
		return nil
	case "h3 upload":
		return h3echo(client, base, 3000000)
	case "h3 download":
		_, body, err := h3get(client, base+"/bytes/5000000")
		if err == nil && !bytes.Equal(body, pattern(5000000, 5)) {
			err = fmt.Errorf("%d bytes, not the ones sent", len(body))
		}
		return err
	case "h3 many":
		var group sync.WaitGroup
		failures := make(chan error, 200)
		for i := 0; i < 100; i++ {
			group.Add(2)
			go func() {
				defer group.Done()
				if err := h3echo(client, base, 5000); err != nil {
					failures <- err
				}
			}()
			go func() {
				defer group.Done()
				_, body, err := h3get(client, base+"/bytes/20000")
				if err != nil {
					failures <- err
				} else if len(body) != 20000 {
					failures <- fmt.Errorf("%d bytes", len(body))
				}
			}()
		}
		group.Wait()
		close(failures)
		return <-failures
	case "h3 status":
		for _, status := range []int{204, 304, 404, 418, 500} {
			r, _, err := h3get(client, base+"/status/"+strconv.Itoa(status))
			if err != nil {
				return err
			}
			if r.StatusCode != status {
				return fmt.Errorf("status %d for %d", r.StatusCode, status)
			}
		}
		return nil
	case "h3 pieces":
		_, body, err := h3get(client, base+"/pieces")
		if err == nil && string(body) != "piece 0\npiece 1\npiece 2\npiece 3\npiece 4\n" {
			err = fmt.Errorf("got %q", body)
		}
		return err
	case "h3 fields":
		r, _, err := h3get(client, base+"/fields")
		if err != nil {
			return err
		}
		for i := 0; i < 100; i++ {
			if r.Header.Get(fmt.Sprintf("X-Many-%d", i)) != fmt.Sprintf("the value of field %d", i) {
				return fmt.Errorf("field %d is %q", i, r.Header.Get(fmt.Sprintf("X-Many-%d", i)))
			}
		}
		request, _ := http.NewRequest("GET", base+"/count", nil)
		for i := 0; i < 100; i++ {
			request.Header.Set(fmt.Sprintf("X-Many-%d", i), fmt.Sprintf("the value of field %d", i))
		}
		r, err = client.Do(request)
		if err != nil {
			return err
		}
		defer r.Body.Close()
		body, _ := io.ReadAll(r.Body)
		if string(body) != "100" {
			return fmt.Errorf("the server counted %q", body)
		}
		return nil
	case "h3 cancel":
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		request, _ := http.NewRequestWithContext(ctx, "GET", base+"/bytes/20000000", nil)
		r, err := client.Do(request)
		if err != nil {
			return err
		}
		io.ReadFull(r.Body, make([]byte, 100000))
		cancel()
		r.Body.Close()
		_, body, err := h3get(client, base+"/hello")
		if err == nil && string(body) != "hello\n" {
			err = fmt.Errorf("got %q", body)
		}
		return err
	}
	return fmt.Errorf("no such case")
}
