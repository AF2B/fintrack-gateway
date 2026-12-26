package httpapi_test

import (
	"context"
	"net/http"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-domain/calendar"

	"github.com/AF2B/fintrack-gateway/internal/backup"
)

const backupFile = `{"format":"fintrack-backup","version":2,"exported_on":"2026-04-15","ledger":{"a":1},"goals":{"b":2}}`

const oldFile = `{"schemaVersion":1,"lancamentos":[{"valor":0,"data":"2026-04-01","tipo":"saida"}],"historicoArquivos":[],"orcamentosPorMes":{},"recorrentesTemplates":[],"customCategorias":[],"metas":[]}`

// fakeBackup answers with one file, or with the errors it is given.
type fakeBackup struct {
	err       error
	exportErr error
	restored  *backup.File
}

func (b *fakeBackup) Export(context.Context, uuid.UUID, calendar.Date) (*backup.File, error) {
	if b.exportErr != nil {
		return nil, b.exportErr
	}
	return backup.Parse([]byte(backupFile))
}

func (b *fakeBackup) Restore(_ context.Context, _ uuid.UUID, file *backup.File) error {
	b.restored = file
	return b.err
}

func today() calendar.Date {
	return calendar.Month{}.Day(1)
}

func TestExportBackup(t *testing.T) {
	response := newFixture().send(t, signedIn(t, http.MethodGet, "/backup", http.NoBody))

	require.Equal(t, http.StatusOK, response.Code)
	require.JSONEq(t, backupFile, response.Body.String())
	require.Contains(t, response.Header().Get("Content-Disposition"), "fintrack-backup-")
}

// Whatever was exported must come back, and the receipts alone may take 27 MB.
func TestABackupMayBeLargerThanAnyOtherFile(t *testing.T) {
	const largestFile, largestBackup = 32 << 20, 64 << 20
	send := func(size int) int {
		content := backupFile + strings.Repeat(" ", size-len(backupFile))
		return newFixture().send(t, signedIn(t, http.MethodPut, "/backup", strings.NewReader(content))).Code
	}

	require.Equal(t, http.StatusOK, send(largestFile+1))
	require.Equal(t, http.StatusRequestEntityTooLarge, send(largestBackup+1))
}

func TestRestoreBackup(t *testing.T) {
	tests := map[string]struct {
		content    string
		err        error
		wantStatus int
		want       string
	}{
		"accepted":   {backupFile, nil, http.StatusOK, `{"skipped_drafts":0}`},
		"old file":   {oldFile, nil, http.StatusOK, `{"skipped_drafts":1}`},
		"unreadable": {"{}", nil, http.StatusBadRequest, "unreadable_backup"},
		"refused": {
			backupFile, &backup.RefusedError{Fields: []string{"ledger.archives[0]"}},
			http.StatusUnprocessableEntity, "ledger.archives[0]",
		},
		"service down": {backupFile, backup.ErrUnavailable, http.StatusBadGateway, "service_unavailable"},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			fixture := newFixture()
			fixture.backup.err = test.err

			response := fixture.send(t, signedIn(t, http.MethodPut, "/backup", strings.NewReader(test.content)))

			require.Equal(t, test.wantStatus, response.Code)
			require.Contains(t, response.Body.String(), test.want)
		})
	}
}
