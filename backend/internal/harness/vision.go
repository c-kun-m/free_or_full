package harness

import (
	"bytes"
	"context"
	"crypto/sha256"
	"image/jpeg"
	"slices"
	"strings"
	"unicode/utf8"

	"phoneassistant/internal/modelid"
	"phoneassistant/internal/storage"
)

const (
	MaxImageBytes = 768 << 10
	maxImageEdge  = 1536
)

// An upload is intentionally separate from a durable storage.Command. The
// answer and the question are ordinary text records, the attachment is not.
type ImageRequest struct {
	RequestID    string `json:"request_id"`
	ModelID      string `json:"model_id"`
	Prompt       string `json:"prompt"`
	JPEG         []byte `json:"jpeg"`
	CloudConsent bool   `json:"cloud_consent,omitempty"`
}

func (rt *Runtime) VisionModels() []string {
	p, ok := rt.model.(interface{ VisionModels() []string })
	if !ok || rt.Demo() {
		return nil
	}
	var out []string
	for _, name := range p.VisionModels() {
		if (strings.HasPrefix(name, "ollama/") || name == modelid.Flash) && slices.Contains(rt.allowed, name) {
			out = append(out, name)
		}
	}
	return out
}

func (rt *Runtime) SubmitImage(ctx context.Context, owner string, req ImageRequest) (storage.Record, error) {
	var empty storage.Record
	if !slices.Contains(rt.VisionModels(), req.ModelID) {
		return empty, &Fault{403, "请在电脑上单独启用所选看图模型"}
	}
	if req.CloudConsent != (req.ModelID == modelid.Flash) {
		return empty, &Fault{403, "本次图片授权与所选模型不符，请核对接收方再发送。"}
	}
	if !requestID.MatchString(req.RequestID) || strings.TrimSpace(req.Prompt) == "" || utf8.RuneCountInString(req.Prompt) > 2000 ||
		len(req.JPEG) == 0 || len(req.JPEG) > MaxImageBytes {
		return empty, ErrInvalid
	}
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	// Read dimensions before allocating pixels. Re-encode so no EXIF, XMP,
	// comment or trailing bytes supplied by the phone reach the model.
	badImage := &Fault{400, "图片格式或大小不合适，请重新选择一张图片"}
	config, err := jpeg.DecodeConfig(bytes.NewReader(req.JPEG))
	if err != nil || config.Width < 1 || config.Height < 1 || config.Width > maxImageEdge || config.Height > maxImageEdge {
		return empty, badImage
	}
	img, err := jpeg.Decode(bytes.NewReader(req.JPEG))
	if err != nil || img.Bounds().Dx() != config.Width || img.Bounds().Dy() != config.Height {
		return empty, badImage
	}
	var clean bytes.Buffer
	for _, q := range []int{90, 75, 55} {
		if err := ctx.Err(); err != nil {
			return empty, err
		}
		clean.Reset()
		if jpeg.Encode(&clean, img, &jpeg.Options{Quality: q}) != nil {
			return empty, badImage
		}
		if clean.Len() <= MaxImageBytes {
			break
		}
	}
	if clean.Len() > MaxImageBytes {
		return empty, badImage
	}
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	digest := sha256.Sum256(req.JPEG)
	cmd := storage.Command{RequestID: req.RequestID, ModelID: req.ModelID, Prompt: req.Prompt, Temporary: true}
	return rt.submit(owner, "chat", cmd, clean.Bytes(), digest[:])
}
