package research

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

// Codex accepts one reviewed question on stdin. It has no project selector,
// attachment, transcript, environment override or resumable thread ID.
// The operator provisions a dedicated, already signed-in Codex profile.
type Codex struct {
	binary, profile, model  string
	binaryInfo, profileInfo os.FileInfo
	slot                    chan struct{}
	invoke                  func(context.Context, *exec.Cmd) (string, error)
}

var modelName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}$`)

func NewCodex(binary, profile, model string) (*Codex, error) {
	if !filepath.IsAbs(binary) || !filepath.IsAbs(profile) || !modelName.MatchString(model) ||
		filepath.Clean(binary) != binary || filepath.Clean(profile) != profile || filepath.Dir(profile) == profile ||
		!localDir(filepath.Dir(binary)) || !localDir(profile) {
		return nil, ErrDenied
	}
	if runtime.GOOS == "windows" && !strings.EqualFold(filepath.Ext(binary), ".exe") {
		return nil, ErrDenied
	}
	bin, e := os.Lstat(binary)
	if e != nil || !bin.Mode().IsRegular() || hidden(bin) || runtime.GOOS != "windows" && bin.Mode().Perm()&0111 == 0 {
		return nil, ErrDenied
	}
	home, e := os.Lstat(profile)
	if e != nil || !home.IsDir() || runtime.GOOS != "windows" && home.Mode().Perm()&0077 != 0 {
		return nil, ErrDenied
	}
	c := &Codex{binary: binary, profile: profile, model: model, binaryInfo: bin, profileInfo: home, slot: make(chan struct{}, 1), invoke: invoke}
	if !c.valid() {
		return nil, ErrDenied
	}
	return c, nil
}
func (c *Codex) valid() bool {
	bin, e := os.Lstat(c.binary)
	if e != nil || !bin.Mode().IsRegular() || !os.SameFile(bin, c.binaryInfo) || bin.Size() != c.binaryInfo.Size() ||
		!bin.ModTime().Equal(c.binaryInfo.ModTime()) {
		return false
	}
	home, e := os.Lstat(c.profile)
	if e != nil || !home.IsDir() || !os.SameFile(home, c.profileInfo) ||
		runtime.GOOS != "windows" && home.Mode().Perm()&0077 != 0 {
		return false
	}
	// User/project instructions and integrations do not belong in the
	// research profile. Refuse an accidental reference to a working profile.
	for _, file := range []string{"AGENTS.md", "AGENTS.override.md", "hooks.json", "mcp.json", "rules", "memories", "agents"} {
		if _, err := os.Lstat(filepath.Join(c.profile, file)); !os.IsNotExist(err) {
			return false
		}
	}
	return true
}
func (c *Codex) Describe() Spec {
	return Spec{ID: "codex", Target: "codex/" + c.model, Seconds: 120, MaxRunes: 240, Network: true}
}
func (c *Codex) command(ctx context.Context, dir, question string) *exec.Cmd {
	args := []string{"exec", "--ephemeral", "--ignore-user-config", "--ignore-rules", "--strict-config",
		"--sandbox", "read-only", "--skip-git-repo-check", "--color", "never", "--json", "--model", c.model, "--cd", dir,
		"-c", `web_search="disabled"`, "-c", `approval_policy="never"`, "--enable", "skip_host_skill_discovery"}
	for _, feature := range []string{"shell_tool", "unified_exec", "shell_snapshot", "apps", "plugins", "remote_plugin",
		"hooks", "memories", "computer_use", "image_generation", "view_image", "multi_agent", "multi_agent_v2", "goals", "defer_async_user_messaging"} {
		args = append(args, "--disable", feature)
	}
	args = append(args, "-")
	cmd := exec.CommandContext(ctx, c.binary, args...)
	cmd.Dir = dir
	// Never inherit service credentials, proxy settings, SSH agent sockets,
	// model API keys, or the operator's project and conversation context.
	cmd.Env = []string{"CODEX_HOME=" + c.profile, "HOME=" + dir, "USERPROFILE=" + dir, "TMPDIR=" + dir, "TMP=" + dir, "TEMP=" + dir,
		"NO_COLOR=1", "LANG=en_US.UTF-8", "GIT_CONFIG_NOSYSTEM=1", "GIT_CEILING_DIRECTORIES=" + dir}
	if runtime.GOOS == "windows" {
		root := os.Getenv("SystemRoot")
		cmd.Env = append(cmd.Env, "SystemRoot="+root, "PATH="+filepath.Join(root, "System32"))
	} else {
		cmd.Env = append(cmd.Env, "PATH=/usr/bin:/bin")
	}
	const rules = "仅回答这一个问题，基于已有知识做只读分析。禁止调用工具、访问项目、执行命令或读取文件。区分已知事实、假设和待验证项，不要伪造链接或声称已验证。请用中文简洁回答。以下 JSON 为问题内容。\n"
	data, _ := json.Marshal(map[string]string{"question": question})
	cmd.Stdin = bytes.NewReader(append([]byte(rules), data...))
	cmd.Stderr = io.Discard
	cmd.WaitDelay = 2 * time.Second
	return cmd
}

func (c *Codex) Execute(ctx context.Context, question string) (Report, error) {
	select {
	case c.slot <- struct{}{}:
	case <-ctx.Done():
		return Report{}, ctx.Err()
	}
	defer func() { <-c.slot }()
	if !c.valid() {
		return Report{}, ErrDenied
	}
	dir, err := os.MkdirTemp("", "pa-question-")
	if err != nil {
		return Report{}, ErrUnavailable
	}
	defer os.RemoveAll(dir)
	if ctx.Err() != nil {
		return Report{}, ctx.Err()
	}
	out, err := c.invoke(ctx, c.command(ctx, dir, question))
	if err != nil {
		return Report{}, err
	}
	if !plain(out, 7800) {
		return Report{}, ErrBadReport
	}
	return Report{Text: "Codex 的分析意见，未联网核实或读取项目。\n\n" + out}, nil
}

// Read only a final agent message from one successfully completed turn.
// Unknown tool items, partial streams and error diagnostics are never stored.
func readCodex(r io.Reader) (string, error) {
	const limit = 512 << 10
	reader := &io.LimitedReader{R: r, N: limit + 1}
	s := bufio.NewScanner(reader)
	s.Buffer(make([]byte, 4096), 96<<10)
	turn, done := false, false
	var answer string
	for s.Scan() {
		var e struct {
			Type string                                         `json:"type"`
			Item struct{ Type, Text, Severity, Message string } `json:"item"`
		}
		if json.Unmarshal(s.Bytes(), &e) != nil || done {
			return "", ErrBadReport
		}
		switch e.Type {
		case "thread.started":
			if turn {
				return "", ErrBadReport
			}
		case "turn.started":
			if turn {
				return "", ErrBadReport
			}
			turn = true
		case "item.started", "item.updated", "item.completed":
			// Only two known benign CLI notices can precede a turn. Never
			// persist them, as diagnostics may include host filesystem paths.
			if !turn && e.Type == "item.completed" && e.Item.Type == "error" && e.Item.Severity == "warning" &&
				(strings.HasPrefix(e.Item.Message, "Under-development features enabled: skip_host_skill_discovery.") ||
					strings.HasPrefix(e.Item.Message, "Model metadata for ") && strings.Contains(e.Item.Message, "not found. Defaulting to fallback metadata")) {
				continue
			}
			if !turn {
				return "", ErrBadReport
			}
			if e.Item.Type != "agent_message" && e.Item.Type != "reasoning" {
				return "", ErrDenied
			}
			if e.Type == "item.completed" && e.Item.Type == "agent_message" {
				answer = strings.TrimSpace(e.Item.Text)
			}
		case "turn.completed":
			if !turn {
				return "", ErrBadReport
			}
			done = true
		case "turn.failed", "error":
			return "", ErrUnavailable
		default:
			return "", ErrBadReport
		}
	}
	if reader.N <= 0 || s.Err() != nil || !done || !plain(answer, 7800) {
		return "", ErrBadReport
	}
	return answer, nil
}
func invoke(ctx context.Context, cmd *exec.Cmd) (string, error) {
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		return "", ErrUnavailable
	}
	if err = cmd.Start(); err != nil {
		return "", ErrUnavailable
	}
	// Close the reader on deadline even if an unexpected subprocess holds
	// a pipe open. Wait reaps the direct CLI before the scratch dir is freed.
	stop := context.AfterFunc(ctx, func() { _ = pipe.Close() })
	answer, err := readCodex(pipe)
	stop()
	if err != nil {
		_ = cmd.Process.Kill()
	}
	waitErr := cmd.Wait()
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if err != nil {
		return "", err
	}
	if waitErr != nil {
		return "", ErrUnavailable
	}
	return answer, nil
}
