package httpapi_test

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-gateway/internal/httpapi"
	"github.com/AF2B/fintrack-gateway/internal/identity"
)

const email = "ana@example.com"

// unreachable points at a port where nothing listens.
func unreachable() httpapi.Services {
	nowhere := &url.URL{Scheme: "http", Host: "127.0.0.1:1"}
	return httpapi.Services{Ledger: nowhere, Goals: nowhere, Reporting: nowhere, Coupons: nowhere}
}

// startService answers every request with a name, and keeps the last request.
func startService(t *testing.T, name string) (address *url.URL, last *http.Request) {
	t.Helper()
	last = &http.Request{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		*last = *r.Clone(r.Context())
		if _, err := io.Copy(io.Discard, r.Body); err != nil {
			return // the gateway gave up on the request
		}
		w.Header().Set("X-Request-ID", "from the service")
		w.WriteHeader(http.StatusTeapot)
		if _, err := io.WriteString(w, name); err != nil {
			t.Error(err)
		}
	}))
	t.Cleanup(server.Close)
	address, err := url.Parse(server.URL)
	require.NoError(t, err)
	return address, last
}

func (f fixture) send(t *testing.T, request *http.Request) *httptest.ResponseRecorder {
	t.Helper()
	recorder := httptest.NewRecorder()
	f.handler.ServeHTTP(recorder, request)
	return recorder
}

func signedIn(t *testing.T, method, path string, body io.Reader) *http.Request {
	t.Helper()
	request := httptest.NewRequestWithContext(t.Context(), method, path, body)
	request.Header.Set("X-Forwarded-Email", email)
	return request
}

func TestEachPathReachesItsService(t *testing.T) {
	ledger, _ := startService(t, "ledger")
	goals, _ := startService(t, "goals")
	reporting, _ := startService(t, "reporting")
	coupons, _ := startService(t, "coupons")
	fixture := newFixture(httpapi.Services{Ledger: ledger, Goals: goals, Reporting: reporting, Coupons: coupons})

	for path, want := range map[string]string{
		"/transactions?month=2026-04": "ledger", "/months/2026-04/close": "ledger", "/archives": "ledger",
		"/accounts": "ledger", "/accounts/1": "ledger", "/transfers": "ledger",
		"/goals": "goals", "/budgets/2026-04/outro": "goals", "/reports/2026-04": "reporting",
		"/coupons/link": "coupons",
	} {
		response := fixture.send(t, signedIn(t, http.MethodGet, path, http.NoBody))
		require.Equal(t, http.StatusTeapot, response.Code, path)
		require.Equal(t, want, response.Body.String(), path)
		require.Equal(t, "no-store", response.Header().Get("Cache-Control"))
		_, err := uuid.Parse(response.Header().Get("X-Request-ID"))
		require.NoError(t, err, "the request ID is the one of the gateway")
	}
}

func TestServiceLearnsOnlyTheOwner(t *testing.T) {
	ledger, received := startService(t, "ledger")
	services := unreachable()
	services.Ledger = ledger
	request := signedIn(t, http.MethodGet, "/transactions?month=2026-04", http.NoBody)
	forged := uuid.NewString()
	request.Header.Set("X-Owner-ID", forged)
	request.Header.Set("Cookie", "session=x")
	request.Header.Set("Authorization", "Bearer x")

	newFixture(services).send(t, request)

	owner, err := uuid.Parse(received.Header.Get("X-Owner-ID"))
	require.NoError(t, err)
	require.NotEqual(t, forged, owner.String())
	require.Equal(t, "month=2026-04", received.URL.RawQuery)
	for _, name := range []string{"Cookie", "Authorization", "X-Forwarded-Email"} {
		require.Empty(t, received.Header.Values(name), name)
	}
}

func TestNobodySignedIn(t *testing.T) {
	fixture := newFixture()
	for _, path := range []string{"/session", "/transactions", "/goals"} {
		require.Equal(t, http.StatusUnauthorized, fixture.get(t, path, "").Code, path)
	}
}

func TestSession(t *testing.T) {
	response := newFixture().send(t, signedIn(t, http.MethodGet, "/session", http.NoBody))

	require.Equal(t, http.StatusOK, response.Code)
	require.JSONEq(t, `{"email":"`+email+`","shared":false}`, response.Body.String())
}

func TestFamilyUsesTheSameOwner(t *testing.T) {
	const holder = "holder@example.com"
	families, err := identity.ParseFamilies(holder + "," + email)
	require.NoError(t, err)
	var owners []string
	ledger := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		owners = append(owners, r.Header.Get("X-Owner-ID"))
	}))
	t.Cleanup(ledger.Close)
	address, err := url.Parse(ledger.URL)
	require.NoError(t, err)
	fixture := newFixtureOf(identity.Proxy, families, httpapi.Services{Ledger: address, Goals: address, Reporting: address, Coupons: address})

	member := signedIn(t, http.MethodGet, "/transactions", http.NoBody)
	require.Equal(t, http.StatusOK, fixture.send(t, member).Code)
	first := signedIn(t, http.MethodGet, "/transactions", http.NoBody)
	first.Header.Set(identity.EmailHeader, holder)
	require.Equal(t, http.StatusOK, fixture.send(t, first).Code)

	require.Len(t, owners, 2)
	require.Equal(t, owners[0], owners[1])
	session := fixture.send(t, signedIn(t, http.MethodGet, "/session", http.NoBody))
	require.JSONEq(t, `{"email":"`+email+`","shared":true}`, session.Body.String())
}

func TestServiceThatDoesNotAnswer(t *testing.T) {
	fixture := newFixture()

	response := fixture.send(t, signedIn(t, http.MethodGet, "/goals", http.NoBody))

	require.Equal(t, http.StatusBadGateway, response.Code)
	require.Contains(t, response.Body.String(), "service_unavailable")
	require.NotContains(t, response.Body.String(), "127.0.0.1")
	require.NotContains(t, fixture.logs.String(), email)
}

func TestAnotherSiteCannotAct(t *testing.T) {
	request := signedIn(t, http.MethodPost, "/transactions", strings.NewReader("{}"))
	request.Header.Set("Sec-Fetch-Site", "cross-site")

	response := newFixture().send(t, request)

	require.Equal(t, http.StatusForbidden, response.Code)
	require.Contains(t, response.Body.String(), "cross_origin")
}

// Without a login, a site that points its name at this machine would read everything.
func TestAnotherNameCannotRead(t *testing.T) {
	fixture := newFixtureIn(identity.Single)
	request := httptest.NewRequestWithContext(t.Context(), http.MethodGet, "/session", http.NoBody)

	request.Host = "localhost:8000"
	require.Equal(t, http.StatusOK, fixture.send(t, request).Code)

	request.Host = "evil.example:8000"
	response := fixture.send(t, request)
	require.Equal(t, http.StatusForbidden, response.Code)
	require.Contains(t, response.Body.String(), "unknown_host")
}

func TestTooLargeRequest(t *testing.T) {
	ledger, _ := startService(t, "ledger")
	services := unreachable()
	services.Ledger = ledger
	body := bytes.NewReader(make([]byte, 33<<20))

	response := newFixture(services).send(t, signedIn(t, http.MethodPost, "/archives", body))

	require.Equal(t, http.StatusRequestEntityTooLarge, response.Code)
}

func TestClientThatLeftIsNotAFailure(t *testing.T) {
	for path, route := range map[string]string{"/goals": "/goals", "/backup": "GET /backup"} {
		t.Run(path, func(t *testing.T) {
			fixture := newFixture()
			fixture.backup.exportErr = fmt.Errorf("read ledger: %w", context.Canceled)
			ctx, leave := context.WithCancel(t.Context())
			leave()

			fixture.send(t, signedIn(t, http.MethodGet, path, http.NoBody).WithContext(ctx))

			require.Equal(t, []observation{{Route: route, Status: 499}}, fixture.observer.observations)
			require.NotContains(t, fixture.logs.String(), `"level":"error"`)
		})
	}
}
