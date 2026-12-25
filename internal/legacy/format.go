package legacy

import (
	"fmt"
	"strconv"

	"github.com/google/uuid"

	"github.com/AF2B/fintrack-domain/calendar"
	"github.com/AF2B/fintrack-domain/category"
	"github.com/AF2B/fintrack-domain/flow"
	"github.com/AF2B/fintrack-domain/money"
)

// ledgerBackup is what the ledger service restores.
type ledgerBackup struct {
	Categories   []categoryItem  `json:"categories"`
	Recurring    []recurringItem `json:"recurring"`
	Archives     []archiveItem   `json:"archives"`
	Transactions []entryItem     `json:"transactions"`
}

type categoryItem struct {
	category.Info

	Removed bool `json:"removed"`
}

type recurringItem struct {
	ID          uuid.UUID       `json:"id"`
	Description string          `json:"description"`
	Category    category.ID     `json:"category"`
	Direction   flow.Direction  `json:"direction"`
	Amount      money.Cents     `json:"amount_cents"`
	Note        string          `json:"note"`
	Day         int             `json:"day"`
	LastMonth   *calendar.Month `json:"last_month"`
}

type archiveItem struct {
	ID           uuid.UUID       `json:"id"`
	Name         string          `json:"name"`
	Origin       string          `json:"origin"`
	Month        *calendar.Month `json:"month"`
	RegisteredOn calendar.Date   `json:"registered_on"`
}

type entryItem struct {
	ID          uuid.UUID      `json:"id"`
	Description string         `json:"description"`
	Category    category.ID    `json:"category"`
	Direction   flow.Direction `json:"direction"`
	Amount      money.Cents    `json:"amount_cents"`
	Date        calendar.Date  `json:"date"`
	Note        string         `json:"note"`
	Installment *installment   `json:"installment,omitempty"`
	ArchiveID   *uuid.UUID     `json:"archive_id,omitempty"`
}

type installment struct {
	PlanID uuid.UUID `json:"plan_id"`
	Number int       `json:"number"`
	Count  int       `json:"count"`
}

// goalsBackup is what the goals service restores. The old applications did not
// record each contribution, only what was saved.
type goalsBackup struct {
	Goals         []goalItem   `json:"goals"`
	Contributions []struct{}   `json:"contributions"`
	Budgets       []budgetItem `json:"budgets"`
}

type goalItem struct {
	ID        uuid.UUID       `json:"id"`
	Name      string          `json:"name"`
	Kind      string          `json:"kind"`
	Target    money.Cents     `json:"target_cents"`
	Saved     money.Cents     `json:"saved_cents"`
	Monthly   money.Cents     `json:"monthly_cents"`
	Deadline  *calendar.Month `json:"deadline"`
	CreatedOn calendar.Date   `json:"created_on"`
}

type budgetItem struct {
	Month    calendar.Month `json:"month"`
	Category category.ID    `json:"category"`
	Limit    money.Cents    `json:"limit_cents"`
}

func parseWhole(text string) (int, error) {
	value, err := strconv.Atoi(text)
	if err != nil {
		return 0, fmt.Errorf("read whole number: %w", err)
	}
	return value, nil
}
