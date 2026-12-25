package httpapi

import (
	"encoding/json"
	"net/http"

	"github.com/AF2B/fintrack-gateway/internal/logging"
)

const (
	contentTypeHeader  = "Content-Type"
	jsonContentType    = "application/json"
	problemContentType = "application/problem+json"
)

// problem is an error the client may see. The code is stable: clients compare
// it, and never the title. Internal details stay in the log.
type problem struct {
	status int
	code   string
	title  string
}

var (
	internalError      = problem{http.StatusInternalServerError, "internal_error", "Something went wrong"}
	unauthenticated    = problem{http.StatusUnauthorized, "unauthenticated", "Nobody is signed in"}
	crossOrigin        = problem{http.StatusForbidden, "cross_origin", "The request comes from another site"}
	tooLarge           = problem{http.StatusRequestEntityTooLarge, "too_large", "The request is too large"}
	unreadableBackup   = problem{http.StatusBadRequest, "unreadable_backup", "The file is not a backup this version can read"}
	invalidValue       = problem{http.StatusUnprocessableEntity, "invalid_value", "Some values are not valid"}
	serviceUnavailable = problem{http.StatusBadGateway, "service_unavailable", "A service does not answer"}
)

// problemBody is the RFC 9457 representation of a problem.
type problemBody struct {
	Title     string `json:"title"`
	Status    int    `json:"status"`
	Code      string `json:"code"`
	RequestID string `json:"request_id"`
	// Fields names the invalid parts of the input, when there are any.
	Fields []string `json:"fields,omitempty"`
}

func (a *api) writeProblem(
	w http.ResponseWriter,
	r *http.Request,
	cause problem,
	fields ...string,
) {
	w.Header().Set(contentTypeHeader, problemContentType)
	a.writeBody(w, r, cause.status, problemBody{
		Title:     cause.title,
		Status:    cause.status,
		Code:      cause.code,
		RequestID: logging.RequestID(r.Context()),
		Fields:    fields,
	})
}

func (a *api) writeJSON(
	w http.ResponseWriter,
	r *http.Request,
	status int,
	body any,
) {
	w.Header().Set(contentTypeHeader, jsonContentType)
	a.writeBody(w, r, status, body)
}

func (a *api) writeBody(
	w http.ResponseWriter,
	r *http.Request,
	status int,
	body any,
) {
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(body); err != nil {
		a.logger.WithContext(r.Context()).WithError(err).Warn("response not written")
	}
}
