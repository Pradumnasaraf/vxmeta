// Package meta serves cloud-init's NoCloud data source over HTTP to the machines of one
// virtax worker, each with its own identity.
package meta

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

// ProfileLabel is the machine label that picks the profile a machine is given. A machine
// without it is given the profile named DefaultProfile, when the config has one.
const (
	ProfileLabel   = "vxmeta.profile"
	DefaultProfile = "default"
)

// Config is what the cluster operator writes under config in the host service's table in
// cluster.toml; the worker hands it to vxmeta as JSON.
type Config struct {
	Profiles map[string]Profile `json:"profiles"`
}

// Profile is the cloud-init data a set of machines is given.
type Profile struct {
	// SSHAuthorizedKeys are the public keys cloud-init lets in as the image's default user.
	SSHAuthorizedKeys []string `json:"ssh_authorized_keys"`
	// UserData is the machine's own user-data: a #cloud-config document or a #! script.
	UserData string `json:"user_data"`
}

// LoadConfig reads and checks the config file the worker names with --config=. A file
// that holds null, as when the operator gives no config, is an empty config.
func LoadConfig(path string) (Config, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return Config{}, fmt.Errorf("read config: %w", err)
	}
	var config Config
	if err := json.Unmarshal(raw, &config); err != nil {
		return Config{}, fmt.Errorf("parse config %s: %w", path, err)
	}
	if err := config.check(); err != nil {
		return Config{}, fmt.Errorf("config %s: %w", path, err)
	}
	return config, nil
}

func (c Config) check() error {
	for name, profile := range c.Profiles {
		if _, err := userDataType(profile.UserData); err != nil {
			return fmt.Errorf("profile %q: %w", name, err)
		}
		for i, key := range profile.SSHAuthorizedKeys {
			if strings.ContainsAny(key, "\r\n") || strings.TrimSpace(key) == "" {
				return fmt.Errorf("profile %q: ssh_authorized_keys[%d] is not one line", name, i)
			}
		}
	}
	return nil
}

// profileFor picks the profile for a machine with these labels. found is false when the
// label names a profile the config does not have; a machine with no label and no default
// profile gets the zero profile.
func (c Config) profileFor(labels map[string]string) (profile Profile, name string, found bool) {
	name, labelled := labels[ProfileLabel]
	if !labelled {
		return c.Profiles[DefaultProfile], DefaultProfile, true
	}
	profile, found = c.Profiles[name]
	return profile, name, found
}
