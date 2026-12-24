package install

import (
	"regexp"
	"strings"
	"testing"
)

func TestScriptsNameTheServer(t *testing.T) {
	for name, s := range map[string]string{
		"install.sh":  Shell("https://fam.example/"),
		"install.ps1": PowerShell("https://fam.example/"),
	} {
		if strings.Contains(s, serverPlaceholder) || !strings.Contains(s, "https://fam.example") || strings.Contains(s, "fam.example/'") ||
			strings.Contains(s, "fam.example/\n") || strings.Contains(s, "fam.example/\r") {
			t.Errorf("%s: server not filled in (without its trailing slash)", name)
		}
	}
	ps := PowerShell("https://fam.example")
	if strings.Contains(strings.ReplaceAll(ps, "\r\n", ""), "\n") {
		t.Error("install.ps1 has bare LF line endings")
	}
	// It must not close the window it's run in (irm | iex runs it in place).
	if regexp.MustCompile(`(?m)^\s*[^#\s].*\bexit\b`).MatchString(ps) {
		t.Error("install.ps1 must throw, not exit")
	}
}
