package research

import (
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Only use an operator-curated public library. Exclusion of common credential
// formats is defense in depth and cannot classify arbitrary private prose.
func publicName(name string) bool {
	if len(name) > maxNameBytes || !utf8.ValidString(name) || strings.TrimSpace(name) != name ||
		strings.HasPrefix(name, ".") || strings.HasPrefix(name, "~") ||
		strings.ContainsAny(name, "/\\:") || !filepath.IsLocal(name) {
		return false
	}
	lower := strings.ToLower(name)
	switch filepath.Ext(lower) {
	case ".md", ".txt":
	default:
		return false
	}
	for _, r := range name {
		if !unicode.IsPrint(r) {
			return false
		}
	}
	for _, word := range []string{"secret", "credential", "token", "private", "id_rsa", "id_ed25519", "keychain", "cookie", "backup", "recovery", "账号", "账单"} {
		if strings.Contains(lower, word) {
			return false
		}
	}
	for _, part := range strings.FieldsFunc(lower, func(r rune) bool { return !unicode.IsLetter(r) }) {
		if part == "key" || part == "keys" || part == "env" || part == "auth" {
			return false
		}
	}
	return !sensitive(lower)
}

func publicText(text string) bool {
	for _, r := range text {
		if r != '\r' && r != '\n' && r != '\t' && (unicode.IsControl(r) || (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069)) {
			return false
		}
	}
	return !sensitive(text)
}

// Drop the entire document rather than risk clipping a secret at the snippet
// boundary. Also exclude local absolute paths.
func sensitive(lower string) bool {
	for _, mark := range []string{
		"ghp_", "github_pat_", "xoxb-", "xoxp-", "-----begin ", "access_token", "refresh_token",
		"api_key", "api_token", "apikey", "api-key", "api key", "client_secret", "client secret", "bearer ",
		"authorization:", "password", "passwd", "passphrase", "private key", "private_key", "ssh-rsa ",
		"密钥", "秘钥", "口令", "凭证", "凭据", "密码", "验证码", "身份证", "令牌",
		"file://", ":\\", `\\`, "/users/", "/home/", "/tmp/", "/var/", "~/",
	} {
		if strings.Contains(lower, mark) {
			return true
		}
	}
	// Do not reject ordinary words such as "task-based" or "Slovakia".
	for _, prefix := range []string{"sk-", "akia", "eyj"} {
		for s := lower; ; {
			i := strings.Index(s, prefix)
			if i < 0 {
				break
			}
			if i == 0 || s[i-1] < 'a' || s[i-1] > 'z' {
				return true
			}
			s = s[i+len(prefix):]
		}
	}
	for _, field := range []string{"token", "secret", "authorization", "access_key"} {
		for s := lower; ; {
			_, tail, ok := strings.Cut(s, field)
			if !ok {
				break
			}
			s = strings.TrimLeft(tail, " \t\"'")
			if len(s) > 0 && (s[0] == '=' || s[0] == ':') {
				return true
			}
		}
	}
	// A path is distinct from an HTTP URL. Avoid returning the directory
	// layout of any local host accidentally mentioned in a public note.
	for i := 0; i < len(lower); i++ {
		if lower[i] == '/' && i+1 < len(lower) && lower[i+1] != '/' &&
			(i == 0 || strings.IndexByte(" \t(\n'\"=[]", lower[i-1]) >= 0) &&
			lower[i+1] > ' ' {
			return true
		}
		if lower[i] == ':' && i > 0 && i+1 < len(lower) && lower[i+1] == '/' &&
			(i == 1 || lower[i-2] < 'a' || lower[i-2] > 'z') {
			return true
		}
	}
	return false
}
