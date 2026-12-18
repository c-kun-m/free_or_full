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
