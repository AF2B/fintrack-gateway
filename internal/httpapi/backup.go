package httpapi

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"

	"github.com/google/uuid"

	"github.com/AF2B/fintrack-domain/calendar"

	"github.com/AF2B/fintrack-gateway/internal/backup"
)

// Backup gathers and puts back everything the platform keeps about an owner.
type Backup interface {
	Export(ctx context.Context, owner uuid.UUID, today calendar.Date) (*backup.File, error)
	Restore(ctx context.Context, owner uuid.UUID, file *backup.File) error
}

func (a *api) backupRoutes(mux *http.ServeMux) {
	mux.Handle("GET /backup", a.identified(http.HandlerFunc(a.handleExport)))
	mux.Handle("PUT /backup", a.identified(http.HandlerFunc(a.handleRestore)))
}

func (a *api) handleExport(w http.ResponseWriter, r *http.Request) {
	today := a.today()
	file, err := a.backup.Export(r.Context(), personOf(r.Context()).Owner, today)
	if err != nil {
		a.writeBackupError(w, r, err)
		return
	}
	name := fmt.Sprintf("fintrack-backup-%s.json", today)
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
	a.writeJSON(w, r, http.StatusOK, file)
}

func (a *api) handleRestore(w http.ResponseWriter, r *http.Request) {
	content, err := io.ReadAll(r.Body) // limited by the middleware
	if err != nil {
		a.writeBackupError(w, r, err)
		return
	}
	file, err := backup.Parse(content)
	if err != nil {
		a.writeBackupError(w, r, err)
		return
	}
	if err := a.backup.Restore(r.Context(), personOf(r.Context()).Owner, file); err != nil {
		a.writeBackupError(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) writeBackupError(w http.ResponseWriter, r *http.Request, cause error) {
	var (
		tooManyBytes *http.MaxBytesError
		refused      *backup.RefusedError
	)
	switch {
	case errors.As(cause, &tooManyBytes):
		a.writeProblem(w, r, tooLarge)
	case errors.Is(cause, backup.ErrUnreadable):
		a.writeProblem(w, r, unreadableBackup)
	case errors.As(cause, &refused):
		a.writeProblem(w, r, invalidValue, refused.Fields...)
	default:
		a.logger.WithContext(r.Context()).WithError(cause).Error("backup failed")
		a.writeProblem(w, r, serviceUnavailable)
	}
}
