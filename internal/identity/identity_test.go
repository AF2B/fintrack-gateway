package identity_test

import (
	"net/http"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-gateway/internal/identity"
)

func TestModeRoundTrip(t *testing.T) {
	for _, mode := range []identity.Mode{identity.Proxy, identity.Single} {
		parsed, err := identity.ParseMode(mode.String())
		require.NoError(t, err)
		require.Equal(t, mode, parsed)
	}
	_, err := identity.ParseMode("open")
	require.ErrorIs(t, err, identity.ErrUnknownMode)
}

func TestProxyIdentifiesByAddress(t *testing.T) {
	ana := identify(t, "ana@example.com")

	require.Equal(t, ana, identify(t, " Ana@Example.com "))
	require.NotEqual(t, ana.Owner, identify(t, "bia@example.com").Owner)
	require.Equal(t, "3de17e8e-dd97-5d2d-aa21-59772e9ca819", ana.Owner.String(), "an owner ID never changes")
}

func TestProxyRefusesWhatItCannotTrust(t *testing.T) {
	headers := map[string][]string{
		"absent":        nil,
		"empty":         {""},
		"not an email":  {"local"},
		"two headers":   {"ana@example.com", "bia@example.com"},
		"joined values": {"ana@example.com, bia@example.com"},
	}
	for name, values := range headers {
		t.Run(name, func(t *testing.T) {
			_, err := identity.Proxy.Identify(&http.Request{Header: http.Header{identity.EmailHeader: values}})
			require.ErrorIs(t, err, identity.ErrUnauthenticated)
		})
	}
	_, err := identity.Mode(0).Identify(&http.Request{})
	require.ErrorIs(t, err, identity.ErrUnauthenticated)
}

func TestSingleIgnoresTheHeader(t *testing.T) {
	header := http.Header{identity.EmailHeader: {"ana@example.com"}}

	person, err := identity.Single.Identify(&http.Request{Host: "localhost", Header: header})

	require.NoError(t, err)
	require.Empty(t, person.Email)
	require.NotEqual(t, identify(t, "ana@example.com").Owner, person.Owner)
}

// Any site can make its own name lead to this machine, and then read the answers.
func TestSingleAnswersOnlyToThisMachine(t *testing.T) {
	for _, host := range []string{
		"localhost", "LOCALHOST:8000", "localhost.:8000", "fintrack.localhost", "127.0.0.1:8000", "[::1]:8000", "::1",
	} {
		_, err := identity.Single.Identify(&http.Request{Host: host})
		require.NoError(t, err, host)
	}
	for _, host := range []string{
		"evil.example", "evil.example:8000", "localhost.evil.example", "evillocalhost", "127.0.0.1.evil.example", "",
	} {
		_, err := identity.Single.Identify(&http.Request{Host: host})
		require.ErrorIs(t, err, identity.ErrUnknownHost, host)
	}
}

func identify(t *testing.T, email string) identity.Person {
	t.Helper()
	person, err := identity.Proxy.Identify(&http.Request{Header: http.Header{identity.EmailHeader: {email}}})
	require.NoError(t, err)
	return person
}
