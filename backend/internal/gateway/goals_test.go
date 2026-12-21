package gateway

import (
	"path/filepath"
	"phoneassistant/internal/goals"
	"testing"
)

func TestGoalEditsAndDeleteAreIdempotent(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "goal.sqlite"))
	defer stop()
	c.pair(code)
	var g, again goals.Goal
	request := goals.Input{Request: "r", Title: "整理课件；准备问答", Method: goals.Manual}
	c.call("POST", "/v2/goals", request, 200, &g)
	c.call("POST", "/v2/goals", request, 200, &again)
	if g.ID != again.ID || len(g.Steps) != 2 {
		t.Fatal(g, again)
	}
	other := request
	other.Title = "changed"
	c.call("POST", "/v2/goals", other, 409, nil)
	other = request
	other.Request = "r2"
	c.call("POST", "/v2/goals", other, 409, nil)
	path := "/v2/goals/" + g.ID
	c.call("POST", path+"/commands", goals.Command{Action: "check", Step: 2, Version: g.Version}, 409, nil)
	c.call("POST", path+"/commands", goals.Command{Action: "check", Step: 1, Version: g.Version}, 200, &g)
	var list []goals.Goal
	c.call("GET", "/v2/goals", nil, 200, &list)
	if len(list) != 1 || list[0].Completed != 1 {
		t.Fatal(list)
	}
	c.call("POST", path+"/commands", goals.Command{Action: "delete", Version: 1}, 409, nil)
	c.call("POST", path+"/commands", goals.Command{Action: "delete", Version: g.Version}, 200, nil)
	c.call("GET", path, nil, 404, nil)
	c.call("POST", "/v2/goals", request, 409, nil)
}

func TestGoalNoticesArePrivateAndCannotRunTasks(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "notices.sqlite"))
	defer stop()
	c.call("GET", "/v2/goals/results", nil, 401, nil)
	c.pair(code)
	var info struct {
		Assistant struct {
			Notices bool `json:"research_notices"`
		}
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !info.Assistant.Notices {
		t.Fatal("missing result capability")
	}
	var initial, after goals.Goal
	c.call("POST", "/v2/goals", goals.Input{Request: "preview", Title: "Weather report", Method: goals.Outline}, 200, &initial)
	var out []goals.ResultNotice
	c.call("GET", "/v2/goals/results", nil, 200, &out)
	if out == nil || len(out) != 0 {
		t.Fatal("empty result must be an empty array")
	}
	c.call("GET", "/v2/goals/"+initial.ID, nil, 200, &after)
	if after.Attempts != 0 || after.Version != initial.Version {
		t.Fatal("preview started work")
	}
}
