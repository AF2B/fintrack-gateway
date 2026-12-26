// Package legacy reads the backups of the two applications that came before the
// platform and kept everything in the browser.
//
// The first one wrote EDN and the second one JSON, with the same content.
package legacy

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"math"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/AF2B/fintrack-domain/calendar"
	"github.com/AF2B/fintrack-domain/category"
	"github.com/AF2B/fintrack-domain/flow"
	"github.com/AF2B/fintrack-domain/money"

	"github.com/AF2B/fintrack-gateway/internal/backup"
)

const (
	// schemaVersion is the only one that both applications ever wrote.
	schemaVersion = "1"
	// serviceName names the old file in a [backup.RefusedError].
	serviceName = "file"

	// byteOrderMark starts a file saved again by some editors.
	byteOrderMark = "\ufeff"

	originClosing = "fechamento"
	originImport  = "importacao"
	oldClosing    = "fechamento-interno"
	defaultKind   = "reserva"

	customPrefix     = "custom-"
	defaultIcon      = "🏷️"
	unnamed          = "Sem descrição"
	unnamedGoal      = "Meta sem nome"
	removedCategory  = "Categoria removida"
	maxLabelLength   = 40
	maxIconLength    = 16
	maxGoalName      = 100
	maxDescription   = 200
	maxNote          = 1000
	monthLength      = len("2006-01")
	dateLength       = len("2006-01-02")
	firstDay         = 1
	lastDay          = 31
	firstInstallment = 1
)

// oldBuiltins are the built-in categories of the two old applications.
var oldBuiltins = [...]string{
	"moradia", "alimentacao", "transporte", "saude", "educacao", "lazer", "assinatura", "outro",
}

// lists are the parts that every old backup has.
var lists = [...]string{
	"lancamentos", "historico-arquivos", "recorrentes-templates", "custom-categorias", "metas",
}

// goalKinds are the kinds of goal, which kept their codes.
var goalKinds = [...]string{defaultKind, "compra", "divida", "investimento"}

// ErrNotLegacy reports a file that no old application wrote.
var ErrNotLegacy = errors.New("not a backup of an old application")

// Converted is an old backup in the current format.
type Converted struct {
	File *backup.File
	// Skipped counts the drafts left behind: rows a person created and never
	// gave an amount to.
	Skipped int
}

// Convert reads an old backup.
//
// Everything with an amount is kept. A row with an amount that cannot be understood
// refuses the whole file.
//
// Parameters:
//   - content: the file, in either format
//   - today: date for what has none
//
// The error is [ErrNotLegacy], or a [backup.RefusedError] with the invalid rows.
func Convert(content []byte, today calendar.Date) (*Converted, error) {
	root, err := read(content)
	if err != nil {
		return nil, err
	}
	c := converter{
		today:      today,
		categories: make(map[string]category.ID),
		labels:     make(map[string]bool),
		archives:   make(map[calendar.Month]uuid.UUID),
		names:      make(map[string]bool),
		used:       make(map[uuid.UUID]bool),
		places:     make(map[place]bool),
	}
	c.convert(root)
	if len(c.refused) > 0 {
		return nil, &backup.RefusedError{Service: serviceName, Fields: c.refused}
	}
	return c.converted()
}

// read accepts either format and checks that the file is what it seems.
func read(content []byte) (*node, error) {
	root, err := parse(bytes.TrimPrefix(content, []byte(byteOrderMark)))
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrNotLegacy, err)
	}
	if root.get("schema-version").text != schemaVersion || root.get("orcamentos-por-mes").kind != object {
		return nil, ErrNotLegacy
	}
	for _, name := range lists {
		if root.get(name).kind != list {
			return nil, ErrNotLegacy
		}
	}
	return root, nil
}

func parse(content []byte) (*node, error) {
	if json.Valid(content) {
		return readJSON(content)
	}
	return readEDN(string(content))
}

// place is the position of an installment, which only one entry can take.
type place struct {
	plan   uuid.UUID
	number int
}

// converter gathers the new backup, and what later parts need to know.
type converter struct {
	today      calendar.Date
	ledger     ledgerBackup
	goals      goalsBackup
	categories map[string]category.ID // by old identifier and by lower-case label
	labels     map[string]bool        // lower-case labels already taken
	archives   map[calendar.Month]uuid.UUID
	names      map[string]bool // names of archives already taken
	used       map[uuid.UUID]bool
	places     map[place]bool
	refused    []string // nil on purpose: almost always empty
	skipped    int
}

// convert follows the order of the links: an entry needs its category and its
// archive.
func (c *converter) convert(root *node) {
	c.addCategories(root.get("custom-categorias").items)
	c.addArchives(root.get("historico-arquivos").items)
	for index := range root.get("lancamentos").items {
		c.addOpenEntry(&root.get("lancamentos").items[index], index)
	}
	for index := range root.get("recorrentes-templates").items {
		c.addRecurring(&root.get("recorrentes-templates").items[index], index)
	}
	for index := range root.get("metas").items {
		c.addGoal(&root.get("metas").items[index], index)
	}
	c.addBudgets(root.get("orcamentos-por-mes"))
}

func (c *converter) addCategories(items []node) {
	for _, builtin := range category.Builtins() {
		// The others came later. In an old file, their name belongs to a category
		// that the person created, and it stays as it was.
		if !slices.Contains(oldBuiltins[:], builtin.ID.String()) {
			continue
		}
		c.categories[builtin.ID.String()] = builtin.ID
		c.categories[strings.ToLower(builtin.Label)] = builtin.ID
		c.labels[strings.ToLower(builtin.Label)] = true
	}
	for index := range items {
		item := &items[index]
		oldID := item.get("id").text
		label := strings.TrimSpace(item.get("label").text)
		if oldID == "" || label == "" {
			c.refuse("custom-categorias", index)
			continue
		}
		icon := strings.TrimSpace(item.get("icon").text)
		if icon == "" || utf8.RuneCountInString(icon) > maxIconLength {
			icon = defaultIcon
		}
		id := category.Custom(c.newID(item.get("id")))
		c.categories[customPrefix+oldID] = id
		if _, taken := c.categories[strings.ToLower(label)]; !taken {
			c.categories[strings.ToLower(label)] = id
		}
		c.ledger.Categories = append(c.ledger.Categories, categoryItem{
			ID: id, Label: c.freeLabel(label), Icon: icon,
		})
	}
}

// freeLabel numbers a label that is already taken: the old applications accepted
// it twice.
func (c *converter) freeLabel(label string) string {
	label = shorten(label, maxLabelLength)
	free := label
	for number := 2; c.labels[strings.ToLower(free)]; number++ {
		suffix := fmt.Sprintf(" (%d)", number)
		free = shorten(label, maxLabelLength-len(suffix)) + suffix
	}
	c.labels[strings.ToLower(free)] = true
	return free
}

func (c *converter) addArchives(items []node) {
	for index := range items {
		item := &items[index]
		name := strings.TrimSpace(item.get("nome").text)
		if name == "" || c.names[name] {
			c.refuse("historico-arquivos", index)
			continue
		}
		c.names[name] = true

		archive := archiveItem{ID: c.newID(nil), Name: name, Origin: originImport, RegisteredOn: c.today}
		if date, err := calendar.ParseDate(prefix(item.get("importado-em").text, dateLength)); err == nil {
			archive.RegisteredOn = date
		}
		month, err := calendar.ParseMonth(prefix(name, monthLength))
		_, closed := c.archives[month]
		if item.get("origem").text == oldClosing && err == nil && !closed {
			archive.Origin = originClosing
			archive.Month = &month
			c.archives[month] = archive.ID
		}
		c.ledger.Archives = append(c.ledger.Archives, archive)
		c.addArchivedEntries(item.get("lancamentos").items, index, &archive)
	}
}

func (c *converter) addArchivedEntries(items []node, archiveIndex int, archive *archiveItem) {
	for index := range items {
		if c.skipsDraft(&items[index]) {
			continue
		}
		entry, accepted := c.entry(&items[index])
		// A closed month only holds its own entries.
		if !accepted || (archive.Month != nil && entry.Date.Month() != *archive.Month) {
			c.refused = append(c.refused, fmt.Sprintf("historico-arquivos[%d].lancamentos[%d]", archiveIndex, index))
			continue
		}
		entry.ArchiveID = &archive.ID
		c.keep(entry)
	}
}

// addOpenEntry keeps an entry that is not in the history. One typed after its
// month was closed joins the closing: a closed month has no open entry.
func (c *converter) addOpenEntry(item *node, index int) {
	if c.skipsDraft(item) {
		return
	}
	entry, accepted := c.entry(item)
	if !accepted {
		c.refuse("lancamentos", index)
		return
	}
	if archiveID, closed := c.archives[entry.Date.Month()]; closed {
		entry.ArchiveID = &archiveID
	}
	c.keep(entry)
}

// skipsDraft leaves behind a row without an amount, whatever else it misses: what
// is not kept must not refuse the rest of the file.
func (c *converter) skipsDraft(item *node) bool {
	amount, err := parseAmount(item.get("valor"))
	isDraft := err == nil && amount == 0
	if isDraft {
		c.skipped++
	}
	return isDraft
}

func (c *converter) keep(entry *entryItem) {
	entry.ID = c.unused(entry.ID)
	if entry.Installment != nil {
		position := place{plan: entry.Installment.PlanID, number: entry.Installment.Number}
		if c.places[position] {
			entry.Installment = nil
		}
		c.places[position] = true
	}
	c.ledger.Transactions = append(c.ledger.Transactions, *entry)
}

func (c *converter) entry(item *node) (entry *entryItem, accepted bool) {
	amount, amountErr := parseAmount(item.get("valor"))
	date, dateErr := calendar.ParseDate(prefix(item.get("data").text, dateLength))
	direction, directionErr := flow.Parse(item.get("tipo").text)
	if amountErr != nil || dateErr != nil || directionErr != nil {
		return nil, false
	}
	description, note := describe(item)
	id, _ := item.get("id").identifier() // the zero value is replaced on keep
	return &entryItem{
		ID:          id,
		Description: description,
		Category:    c.categoryOf(item.get("categoria").text),
		Direction:   direction,
		Amount:      amount,
		Date:        date,
		Note:        note,
		Installment: installmentOf(item),
	}, true
}

func (c *converter) addRecurring(item *node, index int) {
	if c.skipsDraft(item) {
		return
	}
	amount, amountErr := parseAmount(item.get("valor"))
	direction, directionErr := flow.Parse(item.get("tipo").text)
	day, dayErr := parseWhole(item.get("dia").text)
	if amountErr != nil || directionErr != nil || dayErr != nil {
		c.refuse("recorrentes-templates", index)
		return
	}
	description, note := describe(item)
	c.ledger.Recurring = append(c.ledger.Recurring, recurringItem{
		ID:          c.newID(item.get("id")),
		Description: description,
		Category:    c.categoryOf(item.get("categoria").text),
		Direction:   direction,
		Amount:      amount,
		Note:        note,
		Day:         min(max(day, firstDay), lastDay),
		LastMonth:   optionalMonth(item.get("ultimo-mes").text),
	})
}

func (c *converter) addGoal(item *node, index int) {
	target, targetErr := parseAmount(item.get("valor-alvo"))
	saved, savedErr := parseAmount(item.get("saldo-atual"))
	monthly, monthlyErr := parseAmount(item.get("aporte-mensal"))
	if targetErr != nil || savedErr != nil || monthlyErr != nil {
		c.refuse("metas", index)
		return
	}
	if target == 0 {
		c.skipped++
		return
	}
	goal := goalItem{
		ID:        c.newID(item.get("id")),
		Name:      shorten(strings.TrimSpace(item.get("nome").text), maxGoalName),
		Kind:      defaultKind,
		Target:    target,
		Saved:     min(saved, target),
		Monthly:   monthly,
		Deadline:  optionalMonth(item.get("prazo").text),
		CreatedOn: c.today,
	}
	if goal.Name == "" {
		goal.Name = unnamedGoal
	}
	for _, code := range goalKinds {
		if item.get("tipo").text == code {
			goal.Kind = code
		}
	}
	if date, err := calendar.ParseDate(prefix(item.get("criada-em").text, dateLength)); err == nil {
		goal.CreatedOn = date
	}
	c.goals.Goals = append(c.goals.Goals, goal)
}

// addBudgets follows the order of the names, so that the same file always gives
// the same backup.
func (c *converter) addBudgets(months *node) {
	for _, name := range slices.Sorted(maps.Keys(months.fields)) {
		month, err := calendar.ParseMonth(name)
		if err != nil {
			c.refused = append(c.refused, "orcamentos-por-mes."+name)
			continue
		}
		limits := months.fields[name]
		c.addMonthBudgets(month, &limits)
	}
}

// addMonthBudgets adds up the limits that end in the same category, as the ones
// of unknown categories do: a category has one budget in a month.
func (c *converter) addMonthBudgets(month calendar.Month, limits *node) {
	positions := make(map[category.ID]int, len(limits.fields))
	for _, oldID := range slices.Sorted(maps.Keys(limits.fields)) {
		limit := limits.fields[oldID]
		amount, err := parseAmount(&limit)
		if err != nil {
			c.refused = append(c.refused, "orcamentos-por-mes."+month.String()+"."+oldID)
			continue
		}
		if amount == 0 {
			continue // both applications read zero as no budget
		}
		id := c.categoryOf(oldID)
		if position, repeated := positions[id]; repeated {
			c.goals.Budgets[position].Limit += amount
			continue
		}
		positions[id] = len(c.goals.Budgets)
		c.goals.Budgets = append(c.goals.Budgets, budgetItem{Month: month, Category: id, Limit: amount})
	}
}

// categoryOf finds a category by identifier or label. One that a person deleted
// comes back as removed, so its entries stay together.
func (c *converter) categoryOf(old string) category.ID {
	if id, known := c.categories[old]; known {
		return id
	}
	if id, known := c.categories[strings.ToLower(old)]; known {
		return id
	}
	id, err := category.Parse(old)
	if err != nil {
		return category.Other
	}
	c.categories[old] = id
	c.ledger.Categories = append(c.ledger.Categories, categoryItem{
		ID:      id,
		Label:   removedCategory,
		Icon:    defaultIcon,
		Removed: true,
	})
	return id
}

// newID keeps the identifier of an item when it is valid and still free.
func (c *converter) newID(item *node) uuid.UUID {
	if item == nil {
		return c.unused(uuid.Nil)
	}
	id, _ := item.identifier() // the zero value is replaced
	return c.unused(id)
}

func (c *converter) unused(id uuid.UUID) uuid.UUID {
	if id == uuid.Nil || c.used[id] {
		id = uuid.New()
	}
	c.used[id] = true
	return id
}

func (c *converter) refuse(name string, index int) {
	c.refused = append(c.refused, fmt.Sprintf("%s[%d]", name, index))
}

func (c *converter) converted() (*Converted, error) {
	ledger, ledgerErr := json.Marshal(c.ledger)
	goals, goalsErr := json.Marshal(c.goals)
	if err := errors.Join(ledgerErr, goalsErr); err != nil {
		return nil, fmt.Errorf("write converted backup: %w", err)
	}
	return &Converted{
		File: &backup.File{
			Format:     backup.Format,
			Version:    backup.Version,
			ExportedOn: c.today,
			Ledger:     ledger,
			Goals:      goals,
		},
		Skipped: c.skipped,
	}, nil
}

// describe returns the description and the note of an item. A description that is too
// long moves whole to the note, if both fit there.
func describe(item *node) (description, note string) {
	full := strings.TrimSpace(item.get("descricao").text)
	note = shorten(strings.TrimSpace(item.get("nota").text), maxNote)
	if full == "" {
		return unnamed, note
	}
	description = shorten(full, maxDescription)
	if description != full {
		if both := strings.TrimSpace(full + "\n" + note); utf8.RuneCountInString(both) <= maxNote {
			note = both
		}
	}
	return description, note
}

func installmentOf(item *node) *installment {
	plan, exists := item.get("parcelamento-id").identifier()
	number, numberErr := parseWhole(item.get("parcela-atual").text)
	count, countErr := parseWhole(item.get("parcelas-totais").text)
	if !exists || numberErr != nil || countErr != nil ||
		number < firstInstallment || number > count || count > math.MaxInt32 { // what the ledger keeps
		return nil
	}
	return &installment{PlanID: plan, Number: number, Count: count}
}

// parseAmount reads a number of reais. An absent one is zero.
func parseAmount(value *node) (money.Cents, error) {
	if value.kind == absent {
		return 0, nil
	}
	amount, err := money.ParseDecimal(value.text)
	if err != nil {
		return 0, fmt.Errorf("read amount: %w", err)
	}
	if amount < 0 {
		return 0, money.ErrInvalidDecimal
	}
	return amount, nil
}

func optionalMonth(text string) *calendar.Month {
	month, err := calendar.ParseMonth(prefix(text, monthLength))
	if err != nil {
		return nil
	}
	return &month
}

func prefix(text string, length int) string {
	return text[:min(length, len(text))]
}

func shorten(text string, limit int) string {
	letters := []rune(text)
	return string(letters[:min(limit, len(letters))])
}
