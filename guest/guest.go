// Package guest holds the agent vxmeta installs into every machine through its user-data.
package guest

import (
	_ "embed"

	"github.com/Pradumnasaraf/vxmeta/internal/meta"
)

var (
	//go:embed vxmeta-reidentify
	reidentify []byte
	//go:embed vxmeta-reidentify.service
	service []byte
	//go:embed 90-vxmeta.rules
	rules []byte
)

// CloudConfig is the cloud-config part that installs and enables the agent.
func CloudConfig() string {
	files := []meta.GuestFile{
		{Path: "/usr/local/sbin/vxmeta-reidentify", Permissions: "0755", Content: reidentify},
		{Path: "/etc/systemd/system/vxmeta-reidentify.service", Permissions: "0644", Content: service},
		{Path: "/etc/udev/rules.d/90-vxmeta.rules", Permissions: "0644", Content: rules},
	}
	// runcmd runs inside cloud-final; queue the start and return, so cloud-init finishes
	// without waiting on the agent, which retries for as long as vxmeta is out of reach.
	enable := []string{
		"systemctl daemon-reload",
		"udevadm control --reload",
		"systemctl enable vxmeta-reidentify.service",
		"systemctl start --no-block vxmeta-reidentify.service",
	}
	return meta.AgentCloudConfig(files, enable)
}
