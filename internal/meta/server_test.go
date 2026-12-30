package meta

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"mime"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/textproto"
	"strings"
	"testing"
)

// fakeResolver knows the machines in it by address.
type fakeResolver map[netip.Addr]Machine

func (f fakeResolver) WhoIs(_ context.Context, addr netip.Addr) (Machine, error) {
	if m, ok := f[addr]; ok {
		return m, nil
	}
	return Machine{}, ErrUnknownCaller
}

type failingResolver struct{}

func (failingResolver) WhoIs(context.Context, netip.Addr) (Machine, error) {
	return Machine{}, errors.New("socket closed")
}

const agent = "#cloud-config\nruncmd:\n  - \"true\"\n"

var (
	web     = netip.MustParseAddr("10.64.0.2")
	fork    = netip.MustParseAddr("10.64.0.3")
	labeled = netip.MustParseAddr("10.64.0.4")
	stray   = netip.MustParseAddr("10.64.0.5")

	machines = fakeResolver{
		web:     {ID: "mch_aaa", Name: "web-1"},
		fork:    {ID: "mch_bbb", Name: "web-1", From: "pnt_ccc"},
		labeled: {ID: "mch_ddd", Name: "DB 1", Labels: map[string]string{ProfileLabel: "db"}},
		stray:   {ID: "mch_eee", Name: "x", Labels: map[string]string{ProfileLabel: "nope"}},
	}

	config = Config{Profiles: map[string]Profile{
		DefaultProfile: {
			SSHAuthorizedKeys: []string{"ssh-ed25519 AAAA web@example"},
			UserData:          "#cloud-config\npackages: [nginx]\n",
		},
		"db": {UserData: "#!/bin/sh\necho db\n"},
	}}
)

func get(t *testing.T, resolver Resolver, from netip.Addr, path string) *httptest.ResponseRecorder {
	t.Helper()
	server := NewServer(config, resolver, agent, slog.New(slog.NewTextHandler(io.Discard, nil)))
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.RemoteAddr = netip.AddrPortFrom(from, 40000).String()
	rec := httptest.NewRecorder()
	server.Handler().ServeHTTP(rec, req)
	return rec
}

func TestMetaDataNamesTheCallingMachine(t *testing.T) {
	rec := get(t, machines, web, "/nocloud/meta-data")
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body)
	}
	var got struct {
		InstanceID string   `json:"instance-id"`
		Hostname   string   `json:"local-hostname"`
		Keys       []string `json:"public-keys"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.InstanceID != "mch_aaa" || got.Hostname != "web-1" || len(got.Keys) != 1 {
		t.Fatalf("meta-data %+v", got)
	}
}

func TestAForkIsANewInstanceWithTheSameName(t *testing.T) {
	var origin, copy Identity
	for addr, into := range map[netip.Addr]*Identity{web: &origin, fork: &copy} {
		rec := get(t, machines, addr, "/vxmeta/v1/identity")
		if err := json.Unmarshal(rec.Body.Bytes(), into); err != nil {
			t.Fatal(err)
		}
	}
	if origin.InstanceID == copy.InstanceID {
		t.Fatalf("fork kept instance id %s", copy.InstanceID)
	}
	if copy.From != "pnt_ccc" || origin.From != "" {
		t.Fatalf("from: origin %q, fork %q", origin.From, copy.From)
	}
}

func TestEveryIdentityCarriesNewEntropy(t *testing.T) {
	seen := map[string]bool{}
	for range 3 {
		var id Identity
		if err := json.Unmarshal(get(t, machines, web, "/vxmeta/v1/identity").Body.Bytes(), &id); err != nil {
			t.Fatal(err)
		}
		if len(id.Entropy) != 64 || seen[id.Entropy] {
			t.Fatalf("entropy %q: want 64 hex digits, new each time", id.Entropy)
		}
		seen[id.Entropy] = true
	}
}

func TestUserDataJoinsTheProfileAndTheAgent(t *testing.T) {
	for _, tc := range []struct {
		name     string
		from     netip.Addr
		wantType string
		wantBody string
		wantHost string
		wantKeys string
	}{
		{"cloud-config", web, "text/cloud-config", "packages: [nginx]", `"web-1"`, `["ssh-ed25519 AAAA web@example"]`},
		{"script", labeled, "text/x-shellscript", "echo db", `"db-1"`, `[]`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rec := get(t, machines, tc.from, "/nocloud/user-data")
			if rec.Code != http.StatusOK {
				t.Fatalf("status %d: %s", rec.Code, rec.Body)
			}
			parts := readParts(t, rec.Body.String())
			if len(parts) != 3 {
				t.Fatalf("got %d parts, want the profile's, the identity and the agent's", len(parts))
			}
			if !strings.HasPrefix(parts[0].Header.Get("Content-Type"), tc.wantType) ||
				!strings.Contains(parts[0].Body, tc.wantBody) {
				t.Fatalf("profile part %+v", parts[0])
			}
			if !strings.Contains(parts[1].Body, "hostname: "+tc.wantHost+"\n") ||
				!strings.Contains(parts[1].Body, "ssh_authorized_keys: "+tc.wantKeys+"\n") {
				t.Fatalf("identity part %+v", parts[1])
			}
			if parts[2].Body != agent {
				t.Fatalf("agent part %+v", parts[2])
			}
			for _, p := range parts[1:] {
				if !strings.HasPrefix(p.Header.Get("Merge-Type"), "list(append)") {
					t.Fatalf("vxmeta's part does not append: %+v", p)
				}
			}
			if !strings.Contains(parts[1].Header.Get("Merge-Type"), "dict(replace") {
				t.Fatalf("the identity does not win over the profile's host name: %+v", parts[1])
			}
		})
	}
}

func TestRefusals(t *testing.T) {
	for _, tc := range []struct {
		name     string
		resolver Resolver
		from     netip.Addr
		want     int
	}{
		{"unknown caller", machines, netip.MustParseAddr("192.0.2.1"), http.StatusForbidden},
		{"unknown profile", machines, stray, http.StatusNotFound},
		{"worker unreachable", failingResolver{}, web, http.StatusBadGateway},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if rec := get(t, tc.resolver, tc.from, "/nocloud/meta-data"); rec.Code != tc.want {
				t.Fatalf("status %d, want %d: %s", rec.Code, tc.want, rec.Body)
			}
		})
	}
}

func TestHostname(t *testing.T) {
	for name, want := range map[string]string{
		"web-1":                 "web-1",
		"DB 1":                  "db-1",
		"--odd__name--":         "odd--name",
		"":                      "mch-x",
		strings.Repeat("a", 70): strings.Repeat("a", 63),
	} {
		if got := Hostname(Machine{ID: "mch_x", Name: name}); got != want {
			t.Errorf("Hostname(%q) = %q, want %q", name, got, want)
		}
	}
}

func TestConfigRefusesWhatCloudInitCannotRead(t *testing.T) {
	for name, profile := range map[string]Profile{
		"plain text user-data": {UserData: "hello"},
		"multi-line key":       {SSHAuthorizedKeys: []string{"ssh-ed25519 A\nssh-rsa B"}},
		"empty key":            {SSHAuthorizedKeys: []string{" "}},
	} {
		if err := (Config{Profiles: map[string]Profile{"p": profile}}).check(); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

type part struct {
	Header textproto.MIMEHeader
	Body   string
}

// readParts reads a user-data document the way cloud-init does: a MIME message whose
// body is multipart.
func readParts(t *testing.T, doc string) []part {
	t.Helper()
	header, err := textproto.NewReader(bufio.NewReader(strings.NewReader(doc))).ReadMIMEHeader()
	if err != nil {
		t.Fatal(err)
	}
	_, params, err := mime.ParseMediaType(header.Get("Content-Type"))
	if err != nil {
		t.Fatal(err)
	}
	body := doc[strings.Index(doc, "\n\n")+2:]
	reader := multipart.NewReader(strings.NewReader(body), params["boundary"])
	var parts []part
	for {
		p, err := reader.NextPart()
		if errors.Is(err, io.EOF) {
			return parts
		}
		if err != nil {
			t.Fatal(err)
		}
		content, err := io.ReadAll(p)
		if err != nil {
			t.Fatal(err)
		}
		parts = append(parts, part{Header: p.Header, Body: string(content)})
	}
}
