package identity_test

import (
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/AF2B/fintrack-gateway/internal/identity"
)

func TestFamilySharesTheDataOfTheHolder(t *testing.T) {
	families, err := identity.ParseFamilies("Ana@example.com, bia@example.com\r\n\n caio@example.com davi@example.com eva@example.com\n")
	require.NoError(t, err)
	ana, bia, eva := identify(t, "ana@example.com"), identify(t, "BIA@example.com"), identify(t, "eva@example.com")

	require.Equal(t, ana.Owner, families.Join(ana).Owner, "the holder keeps the data from before")
	require.True(t, families.Join(ana).Shared)
	require.Equal(t, ana.Owner, families.Join(bia).Owner)
	require.Equal(t, "bia@example.com", families.Join(bia).Email)
	require.Equal(t, identify(t, "caio@example.com").Owner, families.Join(eva).Owner)
}

func TestWhoHasNoFamilyKeepsTheirOwnData(t *testing.T) {
	families, err := identity.ParseFamilies("ana@example.com,bia@example.com")
	require.NoError(t, err)

	for _, person := range []identity.Person{
		identify(t, "fabio@example.com"),
		identify(t, "xana@example.com"),
		{Owner: identify(t, "ana@example.com").Owner}, // a local installation has no address
	} {
		require.Equal(t, person, families.Join(person))
		require.Equal(t, person, identity.Families{}.Join(person))
	}
}

func TestInvalidFamiliesNeverRepeatAnAddress(t *testing.T) {
	for name, text := range map[string]string{
		"alone":           "ana@example.com",
		"not an address":  "ana@example.com,bia",
		"invalid holder":  "ana,bia@example.com",
		"repeated":        "ana@example.com,ANA@example.com",
		"in two families": "ana@example.com,bia@example.com\ncaio@example.com,bia@example.com",
	} {
		t.Run(name, func(t *testing.T) {
			_, err := identity.ParseFamilies(text)
			require.ErrorIs(t, err, identity.ErrInvalidFamily)
			require.NotContains(t, err.Error(), "ana")
			require.NotContains(t, err.Error(), "@")
		})
	}
}
