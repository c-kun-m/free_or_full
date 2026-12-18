package research

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

const fixtureTurn = `{"type":"thread.started","thread_id":"local"}
{"type":"turn.started"}
{"type":"item.completed","item":{"type":"reasoning","text":"omitted"}}
{"type":"item.completed","item":{"type":"agent_message","text":"结论与待核对的信息"}}
{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":9}}
`

func TestCodexReadOnlyEnvelope(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	if err = os.Chmod(home, 0700); err != nil {
		t.Fatal(err)
	}
	c, err := NewCodex(exe, home, "test-model")
	if err != nil {
		t.Fatal(err)
	}
	reg, err := Register(c)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_ASSISTANT_SECRET", "must-not-pass")
	var dir string
	c.invoke = func(ctx context.Context, cmd *exec.Cmd) (string, error) {
		dir = cmd.Dir
		files, e := os.ReadDir(cmd.Dir)
		if e != nil || len(files) != 0 || cmd.Dir == home || cmd.Path != exe {
			t.Fatal("unexpected working dir", e)
		}
		args := strings.Join(cmd.Args, " ")
		for _, expected := range []string{"--sandbox read-only", "--ephemeral", "--ignore-user-config", "--disable shell_tool", "--disable hooks", "--disable apps", "--disable plugins", "--disable computer_use", "--disable multi_agent", "--disable unified_exec", `web_search="disabled"`, "--model test-model"} {
			if !strings.Contains(args, expected) {
				t.Fatal(expected)
			}
		}
		if strings.Contains(args, "问题") || strings.Contains(args, "--trust") || strings.Contains(args, "--dangerously") || strings.Contains(strings.Join(cmd.Env, ","), "must-not-pass") ||
			!slices.Contains(cmd.Env, "CODEX_HOME="+home) || !slices.Contains(cmd.Env, "HOME="+dir) {
			t.Fatal("unsafe invocation")
		}
		buf, _ := io.ReadAll(cmd.Stdin)
		if !strings.Contains(string(buf), `{"question":"问题 --trust"}`) {
			t.Fatal("bad stdin")
		}
		return readCodex(strings.NewReader(fixtureTurn))
	}
	got, err := reg.Call(t.Context(), "codex", c.Describe().Target, "问题 --trust")
	if err != nil || !strings.Contains(got.Text, "结论") || strings.Contains(got.Text, "omitted") {
		t.Fatal(got, err)
	}
	if _, e := os.Stat(dir); !os.IsNotExist(e) {
		t.Fatal("temp dir remained")
	}
	if err := os.WriteFile(filepath.Join(home, "AGENTS.md"), []byte("unrelated user instructions"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = reg.Call(t.Context(), "codex", c.Describe().Target, "问题 --trust"); err != ErrDenied {
		t.Fatal("profile changed", err)
	}
	if _, err = NewCodex(exe, home, "test-model"); err != ErrDenied {
		t.Fatal(err)
	}
}
func TestCodexRejectsIncompleteAndUnexpectedEvents(t *testing.T) {
	for _, data := range []string{"", "not-json", fixtureTurn + fixtureTurn, strings.ReplaceAll(fixtureTurn, "agent_message", "command_execution"),
		strings.ReplaceAll(fixtureTurn, "agent_message", "file_change"), strings.ReplaceAll(fixtureTurn, "turn.completed", "turn.failed"),
		strings.Split(fixtureTurn, "{\"type\":\"turn.completed\"")[0], strings.Repeat("0", 1<<20),
		strings.ReplaceAll(fixtureTurn, "结论与待核对的信息", " ")} {
		if got, err := readCodex(strings.NewReader(data)); err == nil || got != "" {
			t.Fatal(got, err)
		}
	}
}

// The helper is the test binary, never the user's Codex or account.
func TestLocalToolFixture(t *testing.T) {
	if os.Getenv("PA_INTERNAL_FIXTURE") != "1" {
		return
	}
	if os.Getenv("PA_BLOCK") == "1" {
		time.Sleep(5 * time.Second)
	}
	fmt.Print(fixtureTurn)
	os.Exit(0)
}
func TestCodexProcessSuccessAndDeadline(t *testing.T) {
	exe, _ := os.Executable()
	cmd := exec.CommandContext(t.Context(), exe, "-test.run=^TestLocalToolFixture$")
	cmd.Env = append(os.Environ(), "PA_INTERNAL_FIXTURE=1")
	if out, err := invoke(t.Context(), cmd); err != nil || out != "结论与待核对的信息" {
		t.Fatal(out, err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 120*time.Millisecond)
	defer cancel()
	cmd = exec.CommandContext(ctx, exe, "-test.run=^TestLocalToolFixture$")
	cmd.Env = append(os.Environ(), "PA_INTERNAL_FIXTURE=1", "PA_BLOCK=1")
	start := time.Now()
	if out, err := invoke(ctx, cmd); out != "" || !errors.Is(err, context.DeadlineExceeded) || time.Since(start) > 3*time.Second {
		t.Fatal(out, err)
	}
}
