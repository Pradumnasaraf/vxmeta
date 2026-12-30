package meta

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/netip"
	"strings"
	"time"
)

// Machine is what the worker says of the machine a request comes from.
type Machine struct {
	ID     string
	Name   string
	Labels map[string]string
	// From is the point the machine started from, empty when it booted.
	From string
}

// ErrUnknownCaller is returned by a Resolver when no machine on the worker has the address.
var ErrUnknownCaller = errors.New("no machine on this worker has the address")

// Resolver says which machine has an address. The worker's Hosted.WhoIs is the real one.
type Resolver interface {
	WhoIs(ctx context.Context, addr netip.Addr) (Machine, error)
}

// Server answers cloud-init's NoCloud requests and the guest agent's identity requests.
type Server struct {
	config   Config
	resolver Resolver
	agent    string
	log      *slog.Logger
}

// NewServer returns a Server that gives every machine the agent's cloud-config with its
// user-data.
func NewServer(config Config, resolver Resolver, agent string, log *slog.Logger) *Server {
	return &Server{config: config, resolver: resolver, agent: agent, log: log}
}

// Handler routes the paths vxmeta serves: the NoCloud files under /nocloud/, which the
// seed's #include or a seedfrom address on the kernel command line names, and the agent's
// /vxmeta/v1/identity.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /nocloud/meta-data", s.withMachine(s.metaData))
	mux.HandleFunc("GET /nocloud/user-data", s.withMachine(s.userData))
	mux.HandleFunc("GET /nocloud/vendor-data", s.withMachine(vendorData))
	mux.HandleFunc("GET /vxmeta/v1/identity", s.withMachine(s.identity))
	return mux
}

type machineHandler func(w http.ResponseWriter, r *http.Request, m Machine) int

// withMachine looks up the calling machine by its source address, runs h for it, and
// logs the request. A caller the worker does not know gets 403: the service answers
// machines only.
func (s *Server) withMachine(h machineHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		caller, err := netip.ParseAddrPort(r.RemoteAddr)
		if err != nil {
			http.Error(w, "unreadable caller address", http.StatusBadRequest)
			return
		}
		addr := caller.Addr().Unmap()
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		m, err := s.resolver.WhoIs(ctx, addr)
		switch {
		case errors.Is(err, ErrUnknownCaller):
			s.log.Warn("refused", "caller", addr, "path", r.URL.Path)
			http.Error(w, err.Error(), http.StatusForbidden)
			return
		case err != nil:
			s.log.Error("whois failed", "caller", addr, "error", err)
			http.Error(w, "the worker did not say who is calling", http.StatusBadGateway)
			return
		}
		status := h(w, r, m)
		s.log.Info("answered", "machine", m.ID, "path", r.URL.Path, "status", status,
			"took", time.Since(start))
	}
}

func (s *Server) metaData(w http.ResponseWriter, _ *http.Request, m Machine) int {
	profile, name, found := s.config.profileFor(m.Labels)
	if !found {
		return unknownProfile(w, name)
	}
	// JSON is YAML, and cloud-init reads meta-data as YAML: encoding/json does the quoting.
	return writeJSON(w, map[string]any{
		"instance-id":    instanceID(m),
		"local-hostname": Hostname(m),
		"public-keys":    nonNil(profile.SSHAuthorizedKeys),
	})
}

func (s *Server) userData(w http.ResponseWriter, _ *http.Request, m Machine) int {
	profile, name, found := s.config.profileFor(m.Labels)
	if !found {
		return unknownProfile(w, name)
	}
	body, err := s.composeFor(m, profile)
	if err != nil {
		// LoadConfig checked every profile, so this is a bug, not bad input.
		s.log.Error("compose user-data", "machine", m.ID, "error", err)
		http.Error(w, "user-data could not be composed", http.StatusInternalServerError)
		return http.StatusInternalServerError
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = w.Write(body)
	return http.StatusOK
}

// composeFor is the user-data of a machine: its profile's, then its identity, then the
// agent.
func (s *Server) composeFor(m Machine, profile Profile) ([]byte, error) {
	identity, err := identityCloudConfig(Hostname(m), profile.SSHAuthorizedKeys)
	if err != nil {
		return nil, err
	}
	return composeUserData(profile.UserData, identity, s.agent)
}

// vendorData is empty: NoCloud asks for it, and an absent file would be logged as a
// failure on every boot.
func vendorData(w http.ResponseWriter, _ *http.Request, _ Machine) int {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	return http.StatusOK
}

// Identity is what the guest agent compares with what the machine last knew itself as.
type Identity struct {
	InstanceID string `json:"instance_id"`
	Hostname   string `json:"hostname"`
	From       string `json:"from,omitempty"`
	// Entropy is 32 bytes from the host's random source, hex, new on every request. A fork
	// resumes with its origin's kernel random state, and a guest kernel without the vmgenid
	// driver never reseeds it, so two forks can draw the same "random" SSH host keys. The
	// agent mixes these bytes into the kernel's pool and reseeds it before renewing anything.
	Entropy string `json:"entropy"`
}

func (s *Server) identity(w http.ResponseWriter, _ *http.Request, m Machine) int {
	var entropy [32]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		s.log.Error("read host entropy", "error", err)
		http.Error(w, "no host entropy", http.StatusInternalServerError)
		return http.StatusInternalServerError
	}
	return writeJSON(w, Identity{
		InstanceID: instanceID(m),
		Hostname:   Hostname(m),
		From:       m.From,
		Entropy:    hex.EncodeToString(entropy[:]),
	})
}

// instanceID is the machine's virtax id. A fork is a new machine with a new id, so
// cloud-init and the agent see a new instance exactly when virtax made one.
func instanceID(m Machine) string { return m.ID }

// Hostname is the machine's name made into one DNS label, or its id when the name has
// nothing usable.
func Hostname(m Machine) string {
	if h := dnsLabel(m.Name); h != "" {
		return h
	}
	return dnsLabel(m.ID)
}

func dnsLabel(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
	}
	label := strings.Trim(b.String(), "-")
	if len(label) > 63 {
		label = strings.TrimRight(label[:63], "-")
	}
	return label
}

func unknownProfile(w http.ResponseWriter, name string) int {
	http.Error(w, "no profile "+name+" in vxmeta's config", http.StatusNotFound)
	return http.StatusNotFound
}

func writeJSON(w http.ResponseWriter, v any) int {
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(v); err != nil {
		return http.StatusInternalServerError
	}
	return http.StatusOK
}

func nonNil(keys []string) []string {
	if keys == nil {
		return []string{}
	}
	return keys
}
