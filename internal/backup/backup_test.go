package backup_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-domain/calendar"

	"github.com/AF2B/fintrack-gateway/internal/backup"
)

var errWrite = errors.New("connection lost")

// fakeKeeper holds one value and fails when told to.
type fakeKeeper struct {
	content   string
	failCheck bool
	failWrite bool
	// loseAnswer changes the content once, and still fails.
	loseAnswer bool
	// onWrite runs before each change, when set.
	onWrite func()
}

func (k *fakeKeeper) Read(context.Context, uuid.UUID) (json.RawMessage, error) {
	return json.RawMessage(k.content), nil
}

func (k *fakeKeeper) Write(ctx context.Context, _ uuid.UUID, content json.RawMessage, dryRun bool) error {
	switch {
	case dryRun && k.failCheck:
		return &backup.RefusedError{Service: "goals", Fields: []string{"goals.budgets[0]"}}
	case dryRun:
		return nil
	case k.failWrite:
		return errWrite
	}
	if k.onWrite != nil {
		k.onWrite()
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	k.content = string(content)
	if k.loseAnswer {
		k.loseAnswer = false
		return errWrite
	}
	return nil
}

func TestRestoreBringsBackWhatWasExported(t *testing.T) {
	ledger, goals := &fakeKeeper{content: `{"a":1}`}, &fakeKeeper{content: `{"b":2}`}
	keeper := backup.New(ledger, goals)
	today, err := calendar.ParseDate("2026-04-15")
	require.NoError(t, err)

	file, err := keeper.Export(t.Context(), uuid.New(), today)
	require.NoError(t, err)
	content, err := json.Marshal(file)
	require.NoError(t, err)
	ledger.content, goals.content = "{}", "{}"

	parsed, err := backup.Parse(content)
	require.NoError(t, err)
	require.Equal(t, today, parsed.ExportedOn)
	require.NoError(t, keeper.Restore(t.Context(), uuid.New(), parsed))
	require.JSONEq(t, `{"a":1}`, ledger.content)
	require.JSONEq(t, `{"b":2}`, goals.content)
}

// A service reads an empty part as "this person has nothing", and erases everything.
func TestParseRefusesAFileWithAnEmptyPart(t *testing.T) {
	const file = `{"format":"fintrack-backup","version":2,"exported_on":"2026-04-15","ledger":%s,"goals":%s}`
	const full = `{"a":[]}`
	for _, empty := range []string{"null", "{}", " { } ", "[]", `""`, "0"} {
		for _, content := range []string{fmt.Sprintf(file, empty, full), fmt.Sprintf(file, full, empty)} {
			_, err := backup.Parse([]byte(content))
			require.ErrorIs(t, err, backup.ErrUnreadable, content)
		}
	}
	_, err := backup.Parse(fmt.Appendf(nil, file, full, full))
	require.NoError(t, err)
}

func TestRestoreChangesEverythingOrNothing(t *testing.T) {
	file := &backup.File{Ledger: json.RawMessage(`"new"`), Goals: json.RawMessage(`"new"`)}
	tests := map[string]struct {
		ledger, goals fakeKeeper
	}{
		"goals refuse the file":                 {fakeKeeper{content: "old"}, fakeKeeper{content: "old", failCheck: true}},
		"goals fail while restoring":            {fakeKeeper{content: "old"}, fakeKeeper{content: "old", failWrite: true}},
		"ledger changes and the answer is lost": {fakeKeeper{content: "old", loseAnswer: true}, fakeKeeper{content: "old"}},
		"ledger fails":                          {fakeKeeper{content: "old", failWrite: true}, fakeKeeper{content: "old"}},
	}
	for name, test := range tests {
		t.Run(name, func(t *testing.T) {
			require.Error(t, backup.New(&test.ledger, &test.goals).Restore(t.Context(), uuid.New(), file))
			require.Equal(t, "old", test.ledger.content)
			require.Equal(t, "old", test.goals.content)
		})
	}
}

func TestRestoreFinishesAfterThePersonLeaves(t *testing.T) {
	ctx, leave := context.WithCancel(t.Context())
	ledger, goals := &fakeKeeper{content: "old", onWrite: leave}, &fakeKeeper{content: "old"}
	file := &backup.File{Ledger: json.RawMessage(`"new"`), Goals: json.RawMessage(`"new"`)}

	require.NoError(t, backup.New(ledger, goals).Restore(ctx, uuid.New(), file))
	require.Equal(t, `"new"`, ledger.content)
	require.Equal(t, `"new"`, goals.content)
}

func TestParseRefusesOtherFiles(t *testing.T) {
	for _, content := range []string{
		"", "[]", `{"format":"other","version":2,"ledger":{},"goals":{}}`,
		`{"format":"fintrack-backup","version":3,"ledger":{},"goals":{}}`,
		`{"format":"fintrack-backup","version":2,"ledger":{}}`,
	} {
		_, err := backup.Parse([]byte(content))
		require.ErrorIs(t, err, backup.ErrUnreadable, content)
	}
}
