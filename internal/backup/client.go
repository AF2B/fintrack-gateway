package backup

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/AF2B/fintrack-gateway/internal/logging"
)

const (
	ownerHeader     = "X-Owner-ID"
	requestIDHeader = "X-Request-ID"
	dryRunQuery     = "dry_run"

	requestTimeout   = 15 * time.Second
	maxResponseBytes = 64 << 20
)

// ErrUnavailable reports that a service did not give a usable answer.
var ErrUnavailable = errors.New("service is unavailable")

// RefusedError tells what a service does not accept in a backup.
type RefusedError struct {
	Service string
	Fields  []string
}

// Error names the service and how many items it refused.
func (e *RefusedError) Error() string {
	return fmt.Sprintf("%s refused %d items of the backup", e.Service, len(e.Fields))
}

// Client is the [Keeper] of a remote service; build it with [NewClient].
type Client struct {
	name    string
	address *url.URL
	http    *http.Client
}

var _ Keeper = (*Client)(nil)

// NewClient builds a client.
//
// Parameters:
//   - name: name of the service, to report its problems
//   - service: where it answers
func NewClient(name string, service *url.URL) *Client {
	return &Client{
		name:    name,
		address: service.JoinPath("backup"),
		http:    &http.Client{Timeout: requestTimeout},
	}
}

// Read implements [Keeper].
func (c *Client) Read(ctx context.Context, owner uuid.UUID) (json.RawMessage, error) {
	status, content, err := c.send(ctx, http.MethodGet, c.address, owner, nil)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK || !json.Valid(content) {
		return nil, fmt.Errorf("%w: %s: status %d", ErrUnavailable, c.name, status)
	}
	return content, nil
}

// Write implements [Keeper].
func (c *Client) Write(
	ctx context.Context,
	owner uuid.UUID,
	content json.RawMessage,
	dryRun bool,
) error {
	address := *c.address
	address.RawQuery = url.Values{dryRunQuery: {strconv.FormatBool(dryRun)}}.Encode()
	status, answer, err := c.send(ctx, http.MethodPut, &address, owner, content)
	if err != nil {
		return err
	}
	switch status {
	case http.StatusNoContent:
		return nil
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		return c.refused(answer)
	default:
		return fmt.Errorf("%w: %s: status %d", ErrUnavailable, c.name, status)
	}
}

func (c *Client) send(
	ctx context.Context,
	method string,
	address *url.URL,
	owner uuid.UUID,
	body []byte,
) (status int, content []byte, err error) {
	request, err := http.NewRequestWithContext(ctx, method, address.String(), bytes.NewReader(body))
	if err != nil {
		return 0, nil, fmt.Errorf("build request: %w", err)
	}
	request.Header.Set(ownerHeader, owner.String())
	request.Header.Set(requestIDHeader, logging.RequestID(ctx))

	response, err := c.http.Do(request)
	if err != nil {
		return 0, nil, fmt.Errorf("%w: %s: %w", ErrUnavailable, c.name, err)
	}
	defer func() { err = errors.Join(err, response.Body.Close()) }()
	content, err = io.ReadAll(io.LimitReader(response.Body, maxResponseBytes))
	if err != nil {
		return 0, nil, fmt.Errorf("%w: %s: %w", ErrUnavailable, c.name, err)
	}
	return response.StatusCode, content, nil
}

// refused reads the fields a service complains about. Without them, the whole
// part of that service is what is wrong.
func (c *Client) refused(answer []byte) error {
	var problem struct {
		Fields []string `json:"fields"`
	}
	if err := json.Unmarshal(answer, &problem); err != nil || len(problem.Fields) == 0 {
		return &RefusedError{Service: c.name, Fields: []string{c.name}}
	}
	fields := make([]string, len(problem.Fields))
	for index, field := range problem.Fields {
		fields[index] = c.name + "." + field
	}
	return &RefusedError{Service: c.name, Fields: fields}
}
