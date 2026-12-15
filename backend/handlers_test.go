package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/gin-gonic/gin"
)

func TestMain(m *testing.M) {
	gin.SetMode(gin.TestMode)
	gin.DefaultWriter = io.Discard // keep the request log out of test output
	os.Exit(m.Run())
}

// do sends one request through the real routes (newRouter) and returns the response.
//
// Every case below is rejected BEFORE its handler reaches the database, so db stays
// nil and no Postgres is needed. That is deliberate: if a handler ever starts querying
// before it validates, the nil db makes the test fail loudly instead of passing quietly.
func do(t *testing.T, method, path, body string) *httptest.ResponseRecorder {
	t.Helper()
	var req *http.Request
	if body == "" {
		req = httptest.NewRequest(method, path, nil)
	} else {
		req = httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
	}
	w := httptest.NewRecorder()
	newRouter().ServeHTTP(w, req)
	return w
}

func TestHealth(t *testing.T) {
	w := do(t, http.MethodGet, "/health", "")
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
	if !strings.Contains(w.Body.String(), `"status":"ok"`) {
		t.Errorf("body = %s, want it to contain status ok", w.Body.String())
	}
}

func TestCreateTaskRejectsBadInput(t *testing.T) {
	tests := []struct {
		name, body, wantInBody string
	}{
		{"bad status", `{"title":"x","project_id":1,"status":"nope"}`, "status must be one of"},
		{"bad priority", `{"title":"x","project_id":1,"priority":"urgent"}`, "priority must be one of"},
		{"missing title", `{"project_id":1}`, "title and project_id are required"},
		{"blank title", `{"title":"   ","project_id":1}`, "title and project_id are required"},
		{"missing project", `{"title":"x"}`, "title and project_id are required"},
		{"not json", `{`, "title and project_id are required"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			w := do(t, http.MethodPost, "/tasks", tt.body)
			if w.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400 (body %s)", w.Code, w.Body.String())
			}
			if !strings.Contains(w.Body.String(), tt.wantInBody) {
				t.Errorf("body = %s, want it to contain %q", w.Body.String(), tt.wantInBody)
			}
		})
	}
}

func TestUpdateTaskRejectsBadInput(t *testing.T) {
	tests := []struct {
		name, path, body, wantInBody string
	}{
		{"bad status", "/tasks/1", `{"status":"nope"}`, "status must be one of"},
		{"bad priority", "/tasks/1", `{"priority":"urgent"}`, "priority must be one of"},
		{"empty title", "/tasks/1", `{"title":""}`, "title must not be empty"},
		{"title is a number", "/tasks/1", `{"title":5}`, "title must be a string"},
		{"empty patch", "/tasks/1", `{}`, "no updatable fields"},
		{"only unknown keys", "/tasks/1", `{"project_id":2}`, "no updatable fields"},
		{"id is not a number", "/tasks/abc", `{"status":"done"}`, "invalid id"},
		{"body is not an object", "/tasks/1", `[1]`, "invalid body"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			w := do(t, http.MethodPatch, tt.path, tt.body)
			if w.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400 (body %s)", w.Code, w.Body.String())
			}
			if !strings.Contains(w.Body.String(), tt.wantInBody) {
				t.Errorf("body = %s, want it to contain %q", w.Body.String(), tt.wantInBody)
			}
		})
	}
}

func TestQueriesRequireProjectID(t *testing.T) {
	for _, path := range []string{"/tasks", "/tasks?project_id=abc", "/search", "/search?q=x"} {
		t.Run(path, func(t *testing.T) {
			w := do(t, http.MethodGet, path, "")
			if w.Code != http.StatusBadRequest {
				t.Fatalf("status = %d, want 400 (body %s)", w.Code, w.Body.String())
			}
		})
	}
}

func TestCreateProjectRequiresName(t *testing.T) {
	w := do(t, http.MethodPost, "/projects", `{"description":"no name"}`)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", w.Code)
	}
}
