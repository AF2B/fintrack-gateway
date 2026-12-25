package backup_test

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-gateway/internal/backup"
)

func TestClientTalksToTheService(t *testing.T) {
	owner := uuid.New()
	client := newClient(t, func(w http.ResponseWriter, r *http.Request) {
		assert.Equal(t, owner.String(), r.Header.Get("X-Owner-ID"))
		if r.Method == http.MethodGet {
			reply(t, w, http.StatusOK, `{"a":1}`)
			return
		}
		assert.Equal(t, "/backup?dry_run=true", r.URL.String())
		body, err := io.ReadAll(r.Body)
		assert.NoError(t, err)
		assert.JSONEq(t, `{"a":1}`, string(body))
		w.WriteHeader(http.StatusNoContent)
	})

	content, err := client.Read(t.Context(), owner)
	require.NoError(t, err)
	require.NoError(t, client.Write(t.Context(), owner, content, true))
}

func TestClientNamesWhatWasRefused(t *testing.T) {
	answers := map[string]string{
		`{"fields":["transactions[3]"]}`: "ledger.transactions[3]",
		`{}`:                             "ledger",
	}
	for answer, want := range answers {
		client := newClient(t, func(w http.ResponseWriter, _ *http.Request) {
			reply(t, w, http.StatusUnprocessableEntity, answer)
		})

		err := client.Write(t.Context(), uuid.New(), json.RawMessage("{}"), true)

		var refused *backup.RefusedError
		require.ErrorAs(t, err, &refused)
		require.Equal(t, []string{want}, refused.Fields)
	}
}

func TestClientReportsAServiceThatFails(t *testing.T) {
	client := newClient(t, func(w http.ResponseWriter, _ *http.Request) {
		reply(t, w, http.StatusInternalServerError, "")
	})

	_, err := client.Read(t.Context(), uuid.New())
	require.ErrorIs(t, err, backup.ErrUnavailable)
	require.ErrorIs(t, client.Write(t.Context(), uuid.New(), nil, false), backup.ErrUnavailable)
}

func newClient(t *testing.T, handler http.HandlerFunc) *backup.Client {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	address, err := url.Parse(server.URL)
	require.NoError(t, err)
	return backup.NewClient("ledger", address)
}

func reply(t *testing.T, w http.ResponseWriter, status int, body string) {
	t.Helper()
	w.WriteHeader(status)
	_, err := io.WriteString(w, body)
	assert.NoError(t, err)
}
