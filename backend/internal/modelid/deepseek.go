// Package modelid names the explicitly supported DeepSeek capabilities.
// The host registers bare API names. Clients only see provider-qualified IDs.
package modelid

const (
	FlashName       = "deepseek-flash"
	ProName         = "deepseek-v4-pro"
	Flash           = "deepseek/" + FlashName
	Pro             = "deepseek/" + ProName
	DefaultDeepSeek = FlashName + "," + ProName
)

func DeepSeekChat(id string) bool { return id == Flash || id == Pro }
