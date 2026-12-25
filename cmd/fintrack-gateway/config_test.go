package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/sirupsen/logrus"
	"github.com/stretchr/testify/require"
)

func TestLoadUsesTheDefaults(t *testing.T) {
	settings, err := readConfig("")

	require.NoError(t, err)
	require.Equal(t, ":8080", settings.listenAddress)
	require.Equal(t, "127.0.0.1:9090", settings.adminAddress)
	require.Equal(t, logrus.InfoLevel, settings.logLevel)
	require.Empty(t, settings.sentryDSN)
}

func TestLoadPrefersTheEnvironmentOverTheFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.yaml")
	content := "listen_address: ':7000'\nenvironment: staging\n"
	require.NoError(t, os.WriteFile(path, []byte(content), 0o600))
	t.Setenv("LISTEN_ADDRESS", ":9000")

	settings, err := readConfig(path)

	require.NoError(t, err)
	require.Equal(t, ":9000", settings.listenAddress)
	require.Equal(t, "staging", settings.environment)
}

func TestLoadReportsEveryInvalidSetting(t *testing.T) {
	t.Setenv("LISTEN_ADDRESS", "localhost")
	t.Setenv("LOG_LEVEL", "loud")

	_, err := readConfig("")

	require.ErrorIs(t, err, errInvalidAddress)
	require.ErrorIs(t, err, errInvalidLogLevel)
}
