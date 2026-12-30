package meta

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"mime/multipart"
	"net/textproto"
	"strings"
)

// GuestFile is a file the agent part of the user-data writes into the machine.
type GuestFile struct {
	Path        string
	Permissions string
	Content     []byte
}

// userDataType is the MIME type cloud-init needs for a part of a multipart user-data,
// from the first line of what the operator wrote.
func userDataType(userData string) (string, error) {
	switch {
	case userData == "":
		return "", nil
	case strings.HasPrefix(userData, "#cloud-config"):
		return "text/cloud-config", nil
	case strings.HasPrefix(userData, "#!"):
		return "text/x-shellscript", nil
	default:
		return "", errors.New("user_data starts with neither #cloud-config nor #!")
	}
}

// AgentCloudConfig installs the guest agent: it writes the files and runs the commands
// that enable it.
func AgentCloudConfig(files []GuestFile, enable []string) string {
	var b strings.Builder
	b.WriteString("#cloud-config\nwrite_files:\n")
	for _, f := range files {
		fmt.Fprintf(&b, "  - path: %s\n    permissions: %q\n    encoding: b64\n    content: %s\n",
			f.Path, f.Permissions, base64.StdEncoding.EncodeToString(f.Content))
	}
	b.WriteString("runcmd:\n")
	for _, command := range enable {
		fmt.Fprintf(&b, "  - %q\n", command)
	}
	return b.String()
}

// identityCloudConfig gives a machine its host name and the SSH keys of its profile. The
// values are written as JSON, which YAML reads, so encoding/json does the quoting.
func identityCloudConfig(hostname string, keys []string) (string, error) {
	name, err := json.Marshal(hostname)
	if err != nil {
		return "", err
	}
	list, err := json.Marshal(nonNil(keys))
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("#cloud-config\nhostname: %s\npreserve_hostname: false\nssh_authorized_keys: %s\n", name, list), nil
}

// mergeAfter is the Merge-Type of vxmeta's own parts: their lists are appended to the
// operator's, so an operator's write_files, runcmd and keys keep every entry, and a key the
// operator set, such as hostname, stays the operator's.
const mergeAfter = "list(append)+dict(no_replace,recurse_list)+str()"

// composeUserData joins the operator's user-data, the machine's identity and the agent's
// cloud-config into one MIME multipart document, the form cloud-init reads several parts
// from. The boundary is fixed so the same machine is always answered the same bytes.
func composeUserData(userData, identity, agent string) ([]byte, error) {
	var body bytes.Buffer
	w := multipart.NewWriter(&body)
	if err := w.SetBoundary("vxmeta-part"); err != nil {
		return nil, err
	}
	kind, err := userDataType(userData)
	if err != nil {
		return nil, err
	}
	if kind != "" {
		if err := writePart(w, kind, "", userData); err != nil {
			return nil, err
		}
	}
	for _, part := range []string{identity, agent} {
		if err := writePart(w, "text/cloud-config", mergeAfter, part); err != nil {
			return nil, err
		}
	}
	if err := w.Close(); err != nil {
		return nil, err
	}
	header := "Content-Type: multipart/mixed; boundary=\"vxmeta-part\"\nMIME-Version: 1.0\n\n"
	return append([]byte(header), body.Bytes()...), nil
}

func writePart(w *multipart.Writer, kind, mergeType, content string) error {
	h := textproto.MIMEHeader{}
	h.Set("Content-Type", kind+"; charset=\"utf-8\"")
	if mergeType != "" {
		h.Set("Merge-Type", mergeType)
	}
	part, err := w.CreatePart(h)
	if err != nil {
		return err
	}
	_, err = part.Write([]byte(content))
	return err
}
