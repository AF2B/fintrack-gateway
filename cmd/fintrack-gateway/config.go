package main

import (
	"errors"
	"fmt"
	"net"
	"net/url"
	"time"

	"github.com/sirupsen/logrus"
	"github.com/spf13/viper"

	"github.com/AF2B/fintrack-gateway/internal/httpapi"
	"github.com/AF2B/fintrack-gateway/internal/identity"
)

// Setting names. The environment uses them in upper case: LISTEN_ADDRESS.
const (
	listenAddressKey = "listen_address"
	adminAddressKey  = "admin_address"
	identityModeKey  = "identity_mode"
	familiesKey      = "families"
	ledgerURLKey     = "ledger_url"
	goalsURLKey      = "goals_url"
	reportingURLKey  = "reporting_url"
	couponsURLKey    = "coupons_url"
	logLevelKey      = "log_level"
	environmentKey   = "environment"
	sentryDSNKey     = "sentry_dsn"
	timeZoneKey      = "time_zone"
)

const (
	defaultListenAddress = ":8080"
	defaultAdminAddress  = "127.0.0.1:9090"
	defaultLedgerURL     = "http://127.0.0.1:8081"
	defaultGoalsURL      = "http://127.0.0.1:8082"
	defaultReportingURL  = "http://127.0.0.1:8083"
	defaultCouponsURL    = "http://127.0.0.1:8084"
	defaultLogLevel      = "info"
	defaultEnvironment   = "development"
	defaultTimeZone      = "America/Sao_Paulo"
)

// Errors that [readConfig] reports, one per invalid setting.
var (
	errInvalidAddress  = errors.New("invalid address")
	errInvalidURL      = errors.New("invalid URL")
	errInvalidLogLevel = errors.New("invalid log level")
	errInvalidTimeZone = errors.New("invalid time zone")
)

// config holds validated settings; build it with [readConfig].
type config struct {
	listenAddress string // host:port of the public API
	adminAddress  string // host:port of metrics and profiles: never public
	identityMode  identity.Mode
	families      identity.Families // who shares the data of someone else
	services      httpapi.Services
	environment   string // where the service runs, such as "production"
	sentryDSN     string // empty turns the error reporting off
	logLevel      logrus.Level
	location      *time.Location // decides which day it is
}

// readConfig reads and validates every setting. The environment wins over the file.
//
// Parameters:
//   - path: optional configuration file, or "" to read only the environment
//
// The error joins every invalid setting, so that one run shows them all.
func readConfig(path string) (*config, error) {
	settings, err := readSettings(path)
	if err != nil {
		return nil, err
	}

	level, levelErr := parseLogLevel(settings.GetString(logLevelKey))
	mode, modeErr := identity.ParseMode(settings.GetString(identityModeKey))
	families, familiesErr := identity.ParseFamilies(settings.GetString(familiesKey))
	ledgerURL, ledgerErr := parseURL(ledgerURLKey, settings.GetString(ledgerURLKey))
	goalsURL, goalsErr := parseURL(goalsURLKey, settings.GetString(goalsURLKey))
	reportingURL, reportingErr := parseURL(reportingURLKey, settings.GetString(reportingURLKey))
	couponsURL, couponsErr := parseURL(couponsURLKey, settings.GetString(couponsURLKey))
	location, locationErr := parseTimeZone(settings.GetString(timeZoneKey))
	loaded := &config{
		listenAddress: settings.GetString(listenAddressKey),
		adminAddress:  settings.GetString(adminAddressKey),
		identityMode:  mode,
		families:      families,
		services: httpapi.Services{
			Ledger: ledgerURL, Goals: goalsURL, Reporting: reportingURL, Coupons: couponsURL,
		},
		environment: settings.GetString(environmentKey),
		sentryDSN:   settings.GetString(sentryDSNKey),
		logLevel:    level,
		location:    location,
	}

	err = errors.Join(
		levelErr,
		locationErr,
		modeErr,
		familiesErr,
		ledgerErr,
		goalsErr,
		reportingErr,
		couponsErr,
		checkAddress(listenAddressKey, loaded.listenAddress),
		checkAddress(adminAddressKey, loaded.adminAddress),
	)
	if err != nil {
		return nil, err
	}
	return loaded, nil
}

func readSettings(path string) (*viper.Viper, error) {
	settings := viper.New()
	settings.SetDefault(listenAddressKey, defaultListenAddress)
	settings.SetDefault(adminAddressKey, defaultAdminAddress)
	settings.SetDefault(identityModeKey, identity.Proxy.String())
	settings.SetDefault(ledgerURLKey, defaultLedgerURL)
	settings.SetDefault(goalsURLKey, defaultGoalsURL)
	settings.SetDefault(reportingURLKey, defaultReportingURL)
	settings.SetDefault(couponsURLKey, defaultCouponsURL)
	settings.SetDefault(logLevelKey, defaultLogLevel)
	settings.SetDefault(environmentKey, defaultEnvironment)
	settings.SetDefault(timeZoneKey, defaultTimeZone)
	settings.AutomaticEnv()

	if path == "" {
		return settings, nil
	}
	settings.SetConfigFile(path)
	if err := settings.ReadInConfig(); err != nil {
		return nil, fmt.Errorf("read configuration file: %w", err)
	}
	return settings, nil
}

func parseLogLevel(name string) (logrus.Level, error) {
	level, err := logrus.ParseLevel(name)
	if err != nil {
		return 0, fmt.Errorf("%w: %w", errInvalidLogLevel, err)
	}
	return level, nil
}

func parseTimeZone(name string) (*time.Location, error) {
	location, err := time.LoadLocation(name)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", errInvalidTimeZone, err)
	}
	return location, nil
}

func parseURL(key, address string) (*url.URL, error) {
	parsed, err := url.Parse(address)
	if err != nil || parsed.Host == "" {
		return nil, fmt.Errorf("%w: %s", errInvalidURL, key)
	}
	return parsed, nil
}

func checkAddress(key, address string) error {
	if _, _, err := net.SplitHostPort(address); err != nil {
		return fmt.Errorf("%w: %s=%q", errInvalidAddress, key, address)
	}
	return nil
}
