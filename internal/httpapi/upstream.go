package httpapi

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"time"

	"github.com/AF2B/fintrack-gateway/internal/identity"
	"github.com/AF2B/fintrack-gateway/internal/logging"
)

const (
	ownerHeader = "X-Owner-ID"

	// connectTimeout is short because the services are in the same network: one
	// that takes longer is gone, and the system alone would wait for minutes.
	connectTimeout = 5 * time.Second
	// answerTimeout leaves room for a report, the slowest answer.
	answerTimeout       = 45 * time.Second
	idleTimeout         = 90 * time.Second
	idleConnectionsHost = 32
)

// privateHeaders never leave the gateway: a service needs the owner and nothing
// else about the person.
var privateHeaders = [...]string{"Authorization", "Cookie", identity.EmailHeader, ownerHeader}

// Services tells where each service answers.
type Services struct {
	Ledger    *url.URL
	Goals     *url.URL
	Reporting *url.URL
	Coupons   *url.URL
}

type personKey struct{}

// proxyRoutes sends each path, and everything under it, to its service.
func (a *api) proxyRoutes(mux *http.ServeMux, services Services) {
	transport := newTransport()
	routes := []struct {
		service *url.URL
		paths   []string
	}{
		{services.Ledger, []string{
			"/months", "/transactions", "/transfers", "/accounts", "/categories", "/installment-plans", "/recurring", "/archives",
		}},
		{services.Goals, []string{"/goals", "/budgets"}},
		{services.Reporting, []string{"/reports"}},
		{services.Coupons, []string{"/coupons"}},
	}
	for _, route := range routes {
		handler := a.identified(a.newProxy(route.service, transport))
		for _, path := range route.paths {
			mux.Handle(path, handler)
			mux.Handle(path+"/", handler)
		}
	}
}

func newTransport() *http.Transport {
	return &http.Transport{
		DialContext:           (&net.Dialer{Timeout: connectTimeout}).DialContext,
		ResponseHeaderTimeout: answerTimeout,
		IdleConnTimeout:       idleTimeout,
		MaxIdleConnsPerHost:   idleConnectionsHost,
	}
}

func (a *api) newProxy(service *url.URL, transport http.RoundTripper) http.Handler {
	return &httputil.ReverseProxy{
		Transport: transport,
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(service)
			for _, name := range privateHeaders {
				r.Out.Header.Del(name)
			}
			r.Out.Header.Set(ownerHeader, personOf(r.In.Context()).Owner.String())
			r.Out.Header.Set(requestIDHeader, logging.RequestID(r.In.Context()))
		},
		ModifyResponse: func(response *http.Response) error {
			// The gateway already set its own.
			response.Header.Del(requestIDHeader)
			return nil
		},
		ErrorHandler: a.writeProxyError,
	}
}

func (a *api) writeProxyError(w http.ResponseWriter, r *http.Request, cause error) {
	var tooManyBytes *http.MaxBytesError
	switch {
	case errors.As(cause, &tooManyBytes):
		a.writeProblem(w, r, tooLarge)
	case hasLeft(r, cause):
		a.writeProblem(w, r, clientLeft)
	default:
		a.logger.WithContext(r.Context()).WithError(cause).Error("service does not answer")
		a.writeProblem(w, r, serviceUnavailable)
	}
}

// identified answers 401 to a request from nobody, and 403 to one that came by a
// name of another machine.
func (a *api) identified(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		person, err := a.mode.Identify(r)
		if errors.Is(err, identity.ErrUnknownHost) {
			a.writeProblem(w, r, unknownHost)
			return
		}
		if err != nil {
			a.writeProblem(w, r, unauthenticated)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), personKey{}, a.families.Join(person))))
	})
}

// personOf returns who identified found. It is only called behind it.
func personOf(ctx context.Context) identity.Person {
	person, isKnown := ctx.Value(personKey{}).(identity.Person)
	if !isKnown {
		return identity.Person{}
	}
	return person
}

// handleSession tells the web application who is signed in.
func (a *api) handleSession(w http.ResponseWriter, r *http.Request) {
	person := personOf(r.Context())
	a.writeJSON(w, r, http.StatusOK, struct {
		Email string `json:"email"`
		// Shared tells that what one person changes, others see.
		Shared bool `json:"shared"`
	}{person.Email, person.Shared})
}
