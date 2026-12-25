// Package identity finds out who makes a request.
package identity

import (
	"errors"
	"fmt"
	"net/http"
	"strings"

	"github.com/google/uuid"
)

// EmailHeader carries the address that the login proxy verified. Only that
// proxy may reach the gateway: the header is trusted as it comes.
const EmailHeader = "X-Forwarded-Email"

const (
	codeProxy   = "proxy"
	codeSingle  = "single"
	codeInvalid = "invalid"

	// singleName identifies the only person of a local installation. It cannot
	// clash with an address, which always has an @.
	singleName = "local"
)

// namespace makes the owner IDs of this platform. Changing it would separate
// every person from their data.
var namespace = uuid.MustParse("5d0c1b1e-6c0f-5f0a-9f53-6a0f4c1de7a2")

// Errors reported by this package.
var (
	ErrUnknownMode     = errors.New("unknown identity mode")
	ErrUnauthenticated = errors.New("nobody is signed in")
)

// Mode is the closed set of ways to know who is asking.
type Mode uint8

// Every mode. The zero value is invalid on purpose.
const (
	// Proxy trusts the login proxy in front of the gateway.
	Proxy Mode = iota + 1
	// Single serves one person and asks for nothing. It is only for a gateway
	// that no other machine reaches.
	Single
)

// ParseMode reads the code of a mode. The error is [ErrUnknownMode].
func ParseMode(code string) (Mode, error) {
	switch code {
	case codeProxy:
		return Proxy, nil
	case codeSingle:
		return Single, nil
	default:
		return 0, fmt.Errorf("%w: %q", ErrUnknownMode, code)
	}
}

// String returns the code of the mode.
func (m Mode) String() string {
	switch m {
	case Proxy:
		return codeProxy
	case Single:
		return codeSingle
	}
	return codeInvalid
}

// Person is who makes a request.
type Person struct {
	Owner uuid.UUID // stable, and tells nothing about the person
	Email string    // empty in a single-person installation; never log it
}

// Identify returns who makes a request. The error is [ErrUnauthenticated] when
// the login proxy did not tell.
func (m Mode) Identify(header http.Header) (Person, error) {
	switch m {
	case Single:
		return Person{Owner: ownerOf(singleName)}, nil
	case Proxy:
		return fromProxy(header)
	}
	return Person{}, ErrUnauthenticated
}

// fromProxy accepts exactly one address: a second one means that someone else
// wrote the header too.
func fromProxy(header http.Header) (Person, error) {
	values := header.Values(EmailHeader)
	if len(values) != 1 {
		return Person{}, ErrUnauthenticated
	}
	email := strings.ToLower(strings.TrimSpace(values[0]))
	if !strings.Contains(email, "@") || strings.ContainsAny(email, ", ") {
		return Person{}, ErrUnauthenticated
	}
	return Person{Owner: ownerOf(email), Email: email}, nil
}

func ownerOf(name string) uuid.UUID {
	return uuid.NewSHA1(namespace, []byte(name))
}
