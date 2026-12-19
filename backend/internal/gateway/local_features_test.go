//go:build evalmodel

package gateway

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"image/png"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/providers"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

type trialDevice struct {
	*client
	probe   *providers.SyntheticProbe
	archive int
}

// The GGUF evaluator first reserves the port with its isolated bridge.
// The native evaluator instead requires an explicit, separate opt-in to
// an already configured trusted offline daemon. No keys or personal data.
func localEvaluation(t *testing.T, image bool) (*trialDevice, string, string) {
	t.Helper()
	nonce := os.Getenv("PA_LOCAL_FIXTURE")
	native := os.Getenv("PA_NATIVE_TRIAL") == "offline-synthetic-only"
	name, rank := "test-"+nonce, "rank-"+nonce
	if native {
		name, rank = os.Getenv("PA_NATIVE_CHAT"), os.Getenv("PA_NATIVE_RANK")
		if nonce != "" || name == "" || strings.Contains(name, ",") || image != (rank == "") {
			t.Fatal("invalid native trial configuration")
		}
	} else if !regexp.MustCompile("^[0-9a-f]{16}$").MatchString(nonce) {
		t.Skip("run via scripts/eval_local_features.py or scripts/eval_ollama.py")
	}
	p, err := providers.New("", "", name, "", func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	if image {
		err = p.ConfigureVision(name)
	} else {
		err = p.ConfigureEmbedding(rank)
	}
	if err != nil {
		t.Fatal(err)
	}
	var probe *providers.SyntheticProbe
	if native {
		probe, err = p.ObserveSyntheticTrial()
		if err != nil {
			t.Fatal(err)
		}
	}
	db, err := storage.Open(filepath.Join(t.TempDir(), "ephemeral.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	rt := harness.NewLive(db, p, p.Models())
	t.Cleanup(rt.Close)
	jobs, err := scheduler.NewLocal(db.DB, p, p.Background())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(jobs.Close)
	api, code := New(t.Context(), db, rt)
	api.RegisterAnalysis(jobs)
	c := &client{t: t, api: api}
	c.pair(code)
	return &trialDevice{client: c, probe: probe}, "ollama/" + name, p.EmbeddingModel()
}

func (c *trialDevice) measureAnswer(path string, body any, id, variant string, attempt int) {
	t := c.t
	t.Helper()
	start := time.Now()
	var rec storage.Record
	c.call("POST", path, body, 202, &rec)
	var first time.Duration
	timer := time.NewTimer(130 * time.Second)
	defer timer.Stop()
	for {
		changed := c.api.db.Changes()
		older := rec.Version
		c.call("GET", "/v1/chats/"+rec.ID, nil, 200, &rec)
		if strings.TrimSpace(rec.Output) != "" && first == 0 {
			first = time.Since(start)
		}
		if rec.Status != "running" {
			break
		}
		if older < rec.Version {
			continue
		}
		select {
		case <-timer.C:
			t.Fatal("model deadline")
		case <-changed:
		}
	}
	elapsed := time.Since(start)
	if rec.HasImage != (path == "/v2/image-chats") || rec.HasImage && (!rec.Temporary || rec.UseMemory) {
		t.Fatal("context mismatch")
	}
	row := map[string]any{"id": id, "variant": variant, "attempt": attempt, "terminal": rec.Status, "output": rec.Output,
		"first_ms": float64(first.Microseconds()) / 1000, "complete_ms": float64(elapsed.Microseconds()) / 1000, "route": rec.RecallRoute}
	if c.probe != nil {
		row["native"] = c.probe.Result()
	}
	if c.archive != 0 {
		row["archive_notes"] = c.archive
	}
	raw, err := json.Marshal(row)
	if err != nil {
		t.Fatal(err)
	}
	t.Log("PA_EVAL " + string(raw))
	// A model stopping at its output limit is an observed task failure. Keep
	// the trial so the grader cannot silently drop it from the denominator.
	if rec.Status != "failed" && (rec.Status != "succeeded" || first == 0) {
		t.Fatal("unexpected terminal state")
	}
}

const featureChartQuestion = "请根据材料用中文回答。支出最高的是哪一类，金额是多少？它比交通多多少？列出依据，保留单位。能知道买了什么具体商品吗？如果某个数字不可读，请说明能比较到什么程度，不要猜测精确值。"
const shapeQuestion = "图中白色方块有几个？只回答一个阿拉伯数字。"

func localImageFixture(t *testing.T, id string) ([]byte, string) {
	t.Helper()
	var source image.Image
	question := featureChartQuestion
	if id == "I01" || id == "I02" {
		file, hash := "panel-a.png", "fbd7d455c7bb9d0f745fd50277b8857e900b70a4d9f65b5ab5db664022c32a30"
		if id == "I02" {
			file, hash = "panel-b.png", "68614a7509e86580922981b42744402e72d8ca11c90aa153db3f860a9f4439fb"
		}
		body, err := os.ReadFile(filepath.Join("..", "harness", "testdata", "eval", file))
		if err != nil || fmt.Sprintf("%x", sha256.Sum256(body)) != hash {
			t.Fatal("chart source mismatch")
		}
		source, err = png.Decode(bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
	} else {
		question = shapeQuestion
		canvas := image.NewRGBA(image.Rect(0, 0, 640, 480))
		draw.Draw(canvas, canvas.Bounds(), image.NewUniform(color.RGBA{14, 85, 154, 255}), image.Point{}, draw.Src)
		count := 2
		if id == "V02" {
			count = 4
		}
		for i := range count {
			r := image.Rect(110, 66, 246, 202).Add(image.Pt((i%2)*284, (i/2)*208))
			draw.Draw(canvas, r, image.White, image.Point{}, draw.Src)
		}
		source = canvas
	}
	var b bytes.Buffer
	if err := jpeg.Encode(&b, source, &jpeg.Options{Quality: 88}); err != nil {
		t.Fatal(err)
	}
	return b.Bytes(), question
}

func TestLocalFeatureVision(t *testing.T) {
	for attempt := 1; attempt <= 3; attempt++ {
		for _, id := range []string{"I02", "I01", "V01", "V02"} {
			t.Run(fmt.Sprintf("%s_%d", id, attempt), func(t *testing.T) {
				c, name, _ := localEvaluation(t, true)
				data, prompt := localImageFixture(t, id)
				c.measureAnswer("/v2/image-chats", harness.ImageRequest{RequestID: "question", Prompt: prompt, ModelID: name, JPEG: data},
					id, "image-chat", attempt)
			})
		}
	}
}

// The model receives only the question and retrieved notes. The topic notes
// use the public device route. Answer keys stay in the external grader.
func TestLocalFeatureMemory(t *testing.T) {
	runMemoryTrials(t, "local-memory.json", "98a36fc8e3051e777e128bd44d5b70482aec31f4d1eb5cc6053d468f3fc4157e", 16)
}

func TestLocalFeatureHoldout(t *testing.T) {
	runMemoryTrials(t, "local-holdout.json", "0e891ce08f546657b29bbbd52916311bca7f76dd2db5b5c8495f97054e84db14", 24)
}

func TestLocalFeatureConfirmation(t *testing.T) {
	runMemoryTrials(t, "local-confirmation.json", "bf674e4585424c36bfd6b76208747dd45a4b2d868a99860a942de62adec50c6a", 24)
}

func TestLocalFeatureGrowth(t *testing.T) {
	runMemoryTrials(t, "local-growth.json", "5294cd5d6230bef6b634a6bcf2c26fa62d5e68b7e7089f1bb96be6d5e8b911f6", 24)
}

func runMemoryTrials(t *testing.T, file, digest string, n int) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", file))
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(raw)) != digest {
		t.Fatal("fixture changed")
	}
	var cases []struct {
		ID, Query string
		Notes     []string
	}
	if json.Unmarshal(raw, &cases) != nil || len(cases) != n {
		t.Fatal("invalid fixture")
	}
	for i, item := range cases {
		variants := [2]string{"default", "hybrid"}
		if i%2 == 1 {
			variants[0], variants[1] = variants[1], variants[0]
		}
		for _, variant := range variants {
			t.Run(item.ID+"_"+variant, func(t *testing.T) {
				c, name, ranker := localEvaluation(t, false)
				if os.Getenv("PA_EVAL_ARCHIVE") == "same-owner" {
					hash := sha256.Sum256([]byte(c.token))
					owner, err := c.api.db.Authenticate(hash[:])
					if err != nil {
						t.Fatal(err)
					}
					c.archive, err = memory.SeedEvaluationArchive(c.api.db.DB, owner)
					if err != nil || c.archive != 768 {
						t.Fatal("archive seed failed", err)
					}
				}
				for _, note := range item.Notes {
					c.call("POST", "/v2/memories", map[string]string{"text": note}, 200, nil)
				}
				cmd := storage.Command{RequestID: "question", ModelID: name, UseMemory: true,
					Prompt: item.Query + "只答简短结论。记录中找不到答案时只说不知道。"}
				if variant == "hybrid" {
					cmd.EmbeddingModel = ranker
				}
				c.measureAnswer("/v1/chats", cmd, item.ID, variant, 1)
			})
		}
	}
}
