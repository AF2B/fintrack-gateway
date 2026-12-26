// Package backup gathers what every service keeps about a person in one file,
// and puts it back.
package backup

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"golang.org/x/sync/errgroup"

	"github.com/AF2B/fintrack-domain/calendar"
)

const (
	// Format tells a file of this platform from any other JSON.
	Format = "fintrack-backup"
	// Version changes when an older gateway could not read the file.
	Version = 2
)

// ErrUnreadable reports a file that is not a backup this version can read.
var ErrUnreadable = errors.New("not a readable backup")

// File is a backup. The gateway does not look inside the part of a service.
type File struct {
	Format     string          `json:"format"`
	Version    int             `json:"version"`
	ExportedOn calendar.Date   `json:"exported_on"`
	Ledger     json.RawMessage `json:"ledger"`
	Goals      json.RawMessage `json:"goals"`
}

// Keeper is a service that keeps part of the data.
type Keeper interface {
	// Read returns everything the service keeps about an owner.
	Read(ctx context.Context, owner uuid.UUID) (json.RawMessage, error)
	// Write replaces it. A dry run only checks. The error is a [RefusedError]
	// when the service does not accept the content.
	Write(ctx context.Context, owner uuid.UUID, content json.RawMessage, dryRun bool) error
}

// Backup reads and writes files; build it with [New].
type Backup struct {
	ledger Keeper
	goals  Keeper
}

// New builds a backup over the services that keep data.
func New(ledger, goals Keeper) *Backup {
	return &Backup{ledger: ledger, goals: goals}
}

// Parse reads a file of this platform. The error is [ErrUnreadable].
func Parse(content []byte) (*File, error) {
	var file File
	if err := json.Unmarshal(content, &file); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrUnreadable, err)
	}
	if file.Format != Format || file.Version != Version || !hasContent(file.Ledger) || !hasContent(file.Goals) {
		return nil, ErrUnreadable
	}
	return &file, nil
}

// hasContent tells whether the part of a service is an object with something in it,
// as every export writes, even for a person who has no data. A service would read an
// empty one as an order to erase everything.
func hasContent(part json.RawMessage) bool {
	decoder := json.NewDecoder(bytes.NewReader(part))
	first, err := decoder.Token()
	return err == nil && first == json.Delim('{') && decoder.More()
}

// Export gathers the data of an owner.
func (b *Backup) Export(
	ctx context.Context,
	owner uuid.UUID,
	today calendar.Date,
) (*File, error) {
	file := &File{Format: Format, Version: Version, ExportedOn: today}
	group, ctx := errgroup.WithContext(ctx)
	group.Go(func() (err error) { file.Ledger, err = b.ledger.Read(ctx, owner); return err })
	group.Go(func() (err error) { file.Goals, err = b.goals.Read(ctx, owner); return err })
	if err := group.Wait(); err != nil {
		return nil, fmt.Errorf("export backup: %w", err)
	}
	return file, nil
}

// Restore replaces the data of an owner in every service, or in none.
//
// Both services check the file before either one changes. If a change still
// fails, the ledger goes back to what it was. Once the changes start they go on
// even when the person leaves: stopping halfway would mix two sets of data.
func (b *Backup) Restore(
	ctx context.Context,
	owner uuid.UUID,
	file *File,
) error {
	check, checkCtx := errgroup.WithContext(ctx)
	check.Go(func() error { return b.ledger.Write(checkCtx, owner, file.Ledger, true) })
	check.Go(func() error { return b.goals.Write(checkCtx, owner, file.Goals, true) })
	if err := check.Wait(); err != nil {
		return fmt.Errorf("check backup: %w", err)
	}

	previous, err := b.ledger.Read(ctx, owner)
	if err != nil {
		return fmt.Errorf("keep the current data: %w", err)
	}
	ctx = context.WithoutCancel(ctx)
	if err := b.ledger.Write(ctx, owner, file.Ledger, false); err != nil {
		if _, isRefused := errors.AsType[*RefusedError](err); isRefused {
			return fmt.Errorf("restore ledger: %w", err)
		}
		// The change may be there, with only the answer lost.
		return fmt.Errorf("restore ledger: %w", errors.Join(err, b.ledger.Write(ctx, owner, previous, false)))
	}
	if err := b.goals.Write(ctx, owner, file.Goals, false); err != nil {
		return fmt.Errorf("restore goals: %w", errors.Join(err, b.ledger.Write(ctx, owner, previous, false)))
	}
	return nil
}
