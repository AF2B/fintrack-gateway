// Package httpapi exposes the service over HTTP: routes, middlewares and the
// translation of errors.
package httpapi

import (
	"net/http"
	"time"

	"github.com/sirupsen/logrus"

	"github.com/AF2B/fintrack-domain/calendar"

	"github.com/AF2B/fintrack-gateway/internal/identity"
)

// maxBodyBytes fits the largest file a person sends. Each service has a lower
// limit for everything else.
const maxBodyBytes = 32 << 20

const (
	backupPath = "/backup"
	// maxBackupBytes is the largest answer that the gateway reads from a service when
	// it exports.
	maxBackupBytes = 64 << 20
)

// RequestObserver records the finished requests.
type RequestObserver interface {
	ObserveRequest(route string, status int, duration time.Duration)
}

// Dependencies holds what the API needs. Every field is required, except Families.
type Dependencies struct {
	Logger   *logrus.Logger
	Observer RequestObserver
	Mode     identity.Mode
	Families identity.Families
	Services Services
	Backup   Backup
	// Today returns the current day where the people live.
	Today func() calendar.Date
}

type api struct {
	logger   *logrus.Logger
	observer RequestObserver
	mode     identity.Mode
	families identity.Families
	backup   Backup
	today    func() calendar.Date
}

// New builds the handler of the public API, middlewares included.
func New(dependencies *Dependencies) http.Handler {
	service := &api{
		logger:   dependencies.Logger,
		observer: dependencies.Observer,
		mode:     dependencies.Mode,
		families: dependencies.Families,
		backup:   dependencies.Backup,
		today:    dependencies.Today,
	}
	return service.withMiddlewares(service.routes(dependencies.Services))
}

func (a *api) routes(services Services) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", a.handleHealth)
	mux.HandleFunc("GET /readyz", a.handleHealth)
	mux.Handle("GET /session", a.identified(http.HandlerFunc(a.handleSession)))
	a.backupRoutes(mux)
	a.proxyRoutes(mux, services)
	return mux
}

// handleHealth answers whether the process is alive and able to serve. The
// service keeps nothing, so both questions have the same answer.
func (*api) handleHealth(w http.ResponseWriter, _ *http.Request) {
	w.WriteHeader(http.StatusNoContent)
}
