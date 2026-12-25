package httpapi_test

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/go-cmp/cmp"
	"github.com/google/uuid"
	"github.com/sirupsen/logrus"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-gateway/internal/httpapi"
	"github.com/AF2B/fintrack-gateway/internal/identity"
	"github.com/AF2B/fintrack-gateway/internal/logging"
)

type observation struct {
	Route  string
	Status int
}

type fakeObserver struct {
	observations []observation
}

func (o *fakeObserver) ObserveRequest(route string, status int, _ time.Duration) {
	o.observations = append(o.observations, observation{Route: route, Status: status})
}

type fixture struct {
	handler  http.Handler
	observer *fakeObserver
	logs     *bytes.Buffer
	backup   *fakeBackup
}

func newFixture(services ...httpapi.Services) fixture {
	return newFixtureIn(identity.Proxy, services...)
}

func newFixtureIn(mode identity.Mode, services ...httpapi.Services) fixture {
	return newFixtureOf(mode, identity.Families{}, services...)
}

func newFixtureOf(mode identity.Mode, families identity.Families, services ...httpapi.Services) fixture {
	// Most tests reach no service.
	services = append(services, unreachable())
	logs := &bytes.Buffer{}
	logger := logging.New(logs, logrus.InfoLevel)
	observer := &fakeObserver{}
	keeper := &fakeBackup{}
	return fixture{
		handler: httpapi.New(&httpapi.Dependencies{
			Logger:   logger,
			Observer: observer,
			Mode:     mode,
			Families: families,
			Services: services[0],
			Backup:   keeper,
			Today:    today,
		}),
		observer: observer,
		logs:     logs,
		backup:   keeper,
	}
}

func (f fixture) get(t *testing.T, path, requestID string) *httptest.ResponseRecorder {
	t.Helper()
	recorder := httptest.NewRecorder()
	request := httptest.NewRequestWithContext(t.Context(), http.MethodGet, path, http.NoBody)
	request.Header.Set("X-Request-ID", requestID)
	f.handler.ServeHTTP(recorder, request)
	return recorder
}

func TestRoutes(t *testing.T) {
	tests := []struct {
		name       string
		path       string
		wantStatus int
		wantRoute  string
	}{
		{"alive", "/healthz", http.StatusNoContent, "GET /healthz"},
		{"ready", "/readyz", http.StatusNoContent, "GET /readyz"},
		{"unknown path", "/nope", http.StatusNotFound, "unmatched"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			fixture := newFixture()

			response := fixture.get(t, test.path, "")

			require.Equal(t, test.wantStatus, response.Code)
			want := []observation{{Route: test.wantRoute, Status: test.wantStatus}}
			if diff := cmp.Diff(want, fixture.observer.observations); diff != "" {
				t.Fatalf("observations (-want +got):\n%s", diff)
			}
		})
	}
}

func TestRequestIDReplacesAnInvalidOne(t *testing.T) {
	response := newFixture().get(t, "/healthz", "not-a-uuid")

	requestID, err := uuid.Parse(response.Header().Get("X-Request-ID"))
	require.NoError(t, err)
	require.Equal(t, uuid.Version(7), requestID.Version())
}
