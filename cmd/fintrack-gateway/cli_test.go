package main

import (
	"io"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestVersion(t *testing.T) {
	output, err := execute(t, "version")

	require.NoError(t, err)
	require.NotEmpty(t, output)
}

func TestServeRejectsAnInvalidConfiguration(t *testing.T) {
	t.Setenv("LOG_LEVEL", "loud")

	_, err := execute(t, "serve")

	require.ErrorIs(t, err, errInvalidLogLevel)
}

func execute(t *testing.T, arguments ...string) (string, error) {
	t.Helper()
	var output strings.Builder
	root := newRootCommand()
	root.SetArgs(arguments)
	root.SetOut(&output)
	root.SetErr(io.Discard)
	err := root.ExecuteContext(t.Context())
	return output.String(), err
}
