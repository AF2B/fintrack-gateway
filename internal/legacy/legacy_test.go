package legacy_test

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/google/go-cmp/cmp"
	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-domain/calendar"

	"github.com/AF2B/fintrack-gateway/internal/backup"
	"github.com/AF2B/fintrack-gateway/internal/legacy"
)

// content is what the tests look at in a converted backup.
type content struct {
	Categories []struct {
		ID, Label string
		Removed   bool
	}
	Recurring []struct {
		Description string
		Day         int
		LastMonth   string `json:"last_month"`
	}
	Archives []struct {
		ID, Name, Origin string
		Month            *string
		RegisteredOn     string `json:"registered_on"`
	}
	Transactions []entry
	Goals        []struct {
		Name, Kind, Deadline string
		Target               int64  `json:"target_cents"`
		Saved                int64  `json:"saved_cents"`
		CreatedOn            string `json:"created_on"`
	}
	Budgets []struct {
		Month, Category string
		Limit           int64 `json:"limit_cents"`
	}
}

type entry struct {
	ID, Description, Category, Direction, Date, Note string

	Amount      int64  `json:"amount_cents"`
	ArchiveID   string `json:"archive_id"`
	Installment *struct {
		PlanID        string `json:"plan_id"`
		Number, Count int
	}
}

func TestBothFormatsGiveTheSameBackup(t *testing.T) {
	first := convertFile(t, "testdata/first.edn")
	second := convertFile(t, "testdata/second.json")

	// What had no identifier, or a repeated one, gets a new one each time.
	for _, converted := range []*content{first, second} {
		for index := range converted.Archives {
			for entryIndex := range converted.Transactions {
				if converted.Transactions[entryIndex].ArchiveID == converted.Archives[index].ID {
					converted.Transactions[entryIndex].ArchiveID = converted.Archives[index].Name
				}
			}
			converted.Archives[index].ID = ""
		}
		for index := range converted.Transactions {
			converted.Transactions[index].ID = ""
		}
	}
	if diff := cmp.Diff(first, second); diff != "" {
		t.Fatalf("formats differ (-edn +json):\n%s", diff)
	}
}

func TestConvertKeepsEverything(t *testing.T) {
	converted := convertFile(t, "testdata/first.edn")

	require.Len(t, converted.Categories, 3)
	require.Equal(t, "Pets", converted.Categories[0].Label)
	require.Equal(t, "lazer (2)", converted.Categories[1].Label, "a label is only used once")
	require.True(t, converted.Categories[2].Removed, "an entry still uses a deleted category")

	require.Len(t, converted.Archives, 2)
	closing, imported := converted.Archives[0], converted.Archives[1]
	require.Equal(t, "2026-03", *closing.Month)
	require.Equal(t, "fechamento", closing.Origin)
	require.Equal(t, "importacao", imported.Origin)
	require.Nil(t, imported.Month)

	entries := make(map[string]entry, len(converted.Transactions))
	ids := make(map[string]bool, len(converted.Transactions))
	for _, item := range converted.Transactions {
		entries[item.Description] = item
		ids[item.ID] = true
	}
	require.Len(t, entries, 6)
	require.Len(t, ids, 6, "a repeated identifier is replaced")
	require.EqualValues(t, 3334, entries["Curso (3/3)"].Amount)
	require.Equal(t, 3, entries["Curso (3/3)"].Installment.Number)
	require.Equal(t, "custom-1b2c3d4e-0000-4000-8000-000000000001", entries["Ração \"premium\""].Category)
	require.Equal(t, closing.ID, entries["Aluguel de março"].ArchiveID)
	require.Equal(t, closing.ID, entries["Esquecido"].ArchiveID, "a closed month has no open entry")
	require.Equal(t, imported.ID, entries["Antigo"].ArchiveID)
	require.Equal(t, "entrada", entries["Sem descrição"].Direction)

	require.Equal(t, 5, converted.Recurring[0].Day)
	require.Equal(t, "2026-04", converted.Recurring[0].LastMonth)
	require.Equal(t, "divida", converted.Goals[0].Kind)
	require.EqualValues(t, 100_000, converted.Goals[0].Target)
	require.Equal(t, "2026-12", converted.Goals[0].Deadline)
	require.Len(t, converted.Budgets, 1)
	require.EqualValues(t, 45_050, converted.Budgets[0].Limit)
}

func TestConvertCountsDrafts(t *testing.T) {
	converted, err := legacy.Convert(readFile(t, "testdata/first.edn"), today(t))

	require.NoError(t, err)
	require.Equal(t, 1, converted.Skipped)
}

// The old applications kept rows without a date, and a draft is left behind anyway.
func TestConvertSkipsDraftsThatMissMore(t *testing.T) {
	converted, err := legacy.Convert([]byte(`{
		"schemaVersion": 1, "customCategorias": [], "metas": [], "orcamentosPorMes": {},
		"lancamentos": [{"valor": 0, "data": "", "tipo": "saida"}, {}],
		"recorrentesTemplates": [{"valor": 0, "tipo": "saida", "dia": ""}],
		"historicoArquivos": [{
			"nome": "2026-04", "origem": "fechamento-interno",
			"lancamentos": [{"valor": 0, "data": "2026-05-01", "tipo": "saida"}]
		}]
	}`), today(t))

	require.NoError(t, err)
	require.Equal(t, 4, converted.Skipped)
}

func TestConvertListsWhatItCannotRead(t *testing.T) {
	_, err := legacy.Convert([]byte(`{
		"schemaVersion": 1, "lancamentos": [{"valor": 1, "data": "ontem", "tipo": "saida"}],
		"historicoArquivos": [], "recorrentesTemplates": [{"valor": "x"}], "customCategorias": [],
		"metas": [{"valorAlvo": -1}], "orcamentosPorMes": {"abril": {}}
	}`), today(t))

	var refused *backup.RefusedError
	require.ErrorAs(t, err, &refused)
	require.Equal(t, []string{
		"lancamentos[0]", "recorrentes-templates[0]", "metas[0]", "orcamentos-por-mes.abril",
	}, refused.Fields)
}

// "Salário" became a built-in category after the old files were written.
func TestConvertKeepsTheNameOfACategoryThatIsBuiltinToday(t *testing.T) {
	converted, err := legacy.Convert([]byte(`{
		"schemaVersion": 1, "lancamentos": [], "historicoArquivos": [], "recorrentesTemplates": [],
		"customCategorias": [{"id": "1b2c3d4e-0000-4000-8000-000000000001", "label": "Salário", "icon": "x"}],
		"metas": [], "orcamentosPorMes": {}
	}`), today(t))

	require.NoError(t, err)
	categories := decode(t, converted).Categories
	require.Len(t, categories, 1)
	require.Equal(t, "Salário", categories[0].Label)
}

func TestConvertAddsBudgetsOfTheSameCategory(t *testing.T) {
	converted, err := legacy.Convert([]byte(`{
		"schemaVersion": 1, "lancamentos": [], "historicoArquivos": [], "recorrentesTemplates": [],
		"customCategorias": [], "metas": [], "orcamentosPorMes": {
			"2026-05": {"moradia": 10},
			"2026-04": {"viagens": 100, "brindes": 50.5, "outro": 1, "alimentacao": 7}
		}
	}`), today(t))

	require.NoError(t, err)
	budgets := decode(t, converted).Budgets
	require.Len(t, budgets, 3, "a category has one budget in a month")
	require.Equal(t, "2026-04 alimentacao 700", fmt.Sprint(budgets[0].Month, " ", budgets[0].Category, " ", budgets[0].Limit))
	require.Equal(t, "2026-04 outro 15150", fmt.Sprint(budgets[1].Month, " ", budgets[1].Category, " ", budgets[1].Limit))
	require.Equal(t, "2026-05 moradia 1000", fmt.Sprint(budgets[2].Month, " ", budgets[2].Category, " ", budgets[2].Limit))
}

// The ledger refuses a longer note, and with it the whole file.
func TestConvertKeepsTheNoteWithinItsLimit(t *testing.T) {
	const limit = 1000
	read := func(description, note string) entry {
		file := fmt.Sprintf(`{"schemaVersion":1,"lancamentos":[{"descricao":%q,"nota":%q,"valor":1,`+
			`"data":"2026-04-01","tipo":"saida"}],"historicoArquivos":[],"orcamentosPorMes":{},`+
			`"recorrentesTemplates":[],"customCategorias":[],"metas":[]}`, description, note)
		converted, err := legacy.Convert([]byte(file), today(t))
		require.NoError(t, err)
		return decode(t, converted).Transactions[0]
	}
	long := strings.Repeat("d", 300)

	require.Equal(t, long+"\nx", read(long, "x").Note)
	require.Equal(t, strings.Repeat("n", limit), read(long, strings.Repeat("n", limit)).Note,
		"what the person wrote comes first")
	require.Equal(t, strings.Repeat("ç", limit), read("a", strings.Repeat("ç", limit+1)).Note)
}

// The ledger refuses a larger count, and with it the whole file.
func TestConvertKeepsAnEntryWithAnAbsurdPlan(t *testing.T) {
	read := func(count string) entry {
		file := `{"schemaVersion":1,"lancamentos":[{"descricao":"a","valor":1,"data":"2026-04-01","tipo":"saida",` +
			`"parcelamento-id":"1b2c3d4e-0000-4000-8000-000000000001","parcela-atual":1,"parcelas-totais":` + count +
			`}],"historicoArquivos":[],"orcamentosPorMes":{},"recorrentesTemplates":[],"customCategorias":[],"metas":[]}`
		converted, err := legacy.Convert([]byte(file), today(t))
		require.NoError(t, err)
		return decode(t, converted).Transactions[0]
	}

	require.Equal(t, 2147483647, read("2147483647").Installment.Count)
	require.Nil(t, read("2147483648").Installment)
}

func TestConvertRefusesOtherFiles(t *testing.T) {
	for _, text := range []string{
		"", "{", "[]", "{}", "{:schema-version 2}", `{"schemaVersion": 1}`, "{:a", `{:a "b`, "#",
		strings.Repeat("[", 9000) + strings.Repeat("]", 9000), strings.Repeat("(", 9000),
	} {
		_, err := legacy.Convert([]byte(text), today(t))
		require.ErrorIs(t, err, legacy.ErrNotLegacy, text)
	}
}

// FuzzConvert proves that no file breaks the service, and that whatever is
// accepted has only entries with a real amount.
func FuzzConvert(f *testing.F) {
	for _, path := range []string{"testdata/first.edn", "testdata/second.json"} {
		seed, err := os.ReadFile(path)
		if err != nil {
			f.Fatal(err)
		}
		f.Add(seed)
	}
	f.Add([]byte(`#:a{:_/b [1 2.5M], "c" (nil)}`))
	f.Fuzz(func(t *testing.T, file []byte) {
		converted, err := legacy.Convert(file, today(t))
		if err != nil {
			return
		}
		entries := decode(t, converted).Transactions
		for index := range entries {
			item := &entries[index]
			require.Positive(t, item.Amount)
			require.NotEmpty(t, item.Description)
			require.NotEmpty(t, item.Date)
		}
	})
}

func convertFile(t *testing.T, path string) *content {
	t.Helper()
	converted, err := legacy.Convert(readFile(t, path), today(t))
	require.NoError(t, err)
	return decode(t, converted)
}

func decode(t *testing.T, converted *legacy.Converted) *content {
	t.Helper()
	var decoded content
	require.NoError(t, json.Unmarshal(converted.File.Ledger, &decoded))
	require.NoError(t, json.Unmarshal(converted.File.Goals, &decoded))
	return &decoded
}

func readFile(t *testing.T, path string) []byte {
	t.Helper()
	file, err := os.ReadFile(path)
	require.NoError(t, err)
	return file
}

func today(t *testing.T) calendar.Date {
	t.Helper()
	date, err := calendar.ParseDate("2026-04-15")
	require.NoError(t, err)
	return date
}
