package servicex

import (
	"fmt"
	"os"
	"strconv"
	"time"
)

// Env reads a string from the environment with a fallback.
func Env(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

// MustEnv reads a required string, failing loudly when it is absent.
//
// Used for things with no safe default — a database URL, for instance. A
// service that silently starts against the wrong database because a variable
// was missing is worse than one that refuses to start.
func MustEnv(key string) (string, error) {
	v := os.Getenv(key)
	if v == "" {
		return "", fmt.Errorf("required environment variable %s is not set", key)
	}
	return v, nil
}

// EnvInt reads an integer with a fallback, rejecting values that parse but
// make no sense.
func EnvInt(key string, fallback int) (int, error) {
	raw := os.Getenv(key)
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		return 0, fmt.Errorf("%s=%q is not an integer", key, raw)
	}
	return v, nil
}

// EnvDuration reads a Go duration string with a fallback.
func EnvDuration(key string, fallback time.Duration) (time.Duration, error) {
	raw := os.Getenv(key)
	if raw == "" {
		return fallback, nil
	}
	d, err := time.ParseDuration(raw)
	if err != nil {
		return 0, fmt.Errorf("%s=%q is not a duration (try 30s, 2m)", key, raw)
	}
	return d, nil
}

// AllocID identifies this allocation.
//
// NOMAD_ALLOC_ID when running under Nomad, hostname otherwise so the binary is
// still usable outside the cluster. This ends up in claimed_by, so a stuck
// chunk points at a specific allocation rather than "a worker".
func AllocID(prefix string) string {
	if id := os.Getenv("NOMAD_ALLOC_ID"); id != "" {
		if len(id) > 8 {
			id = id[:8]
		}
		return prefix + "-" + id
	}
	host, err := os.Hostname()
	if err != nil || host == "" {
		return prefix + "-unknown"
	}
	return prefix + "-" + host
}
