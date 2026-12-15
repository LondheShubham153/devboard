package main

import (
	"errors"
	"os"
	"reflect"
	"regexp"
	"sort"
	"strings"
	"testing"
)

func TestValidateEnum(t *testing.T) {
	tests := []struct {
		name    string
		value   string
		allowed []string
		wantErr bool
	}{
		{"valid status", "done", validStatuses, false},
		{"valid priority", "high", validPriorities, false},
		{"unknown status", "nope", validStatuses, true},
		{"empty is not valid", "", validStatuses, true},
		{"case matters", "Done", validStatuses, true},
		{"priority is not a status", "high", validStatuses, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := validateEnum("status", tt.value, tt.allowed)
			if (err != nil) != tt.wantErr {
				t.Fatalf("validateEnum(%q) error = %v, wantErr %v", tt.value, err, tt.wantErr)
			}
		})
	}
}

func TestValidateEnumErrorListsAllowedValues(t *testing.T) {
	err := validateEnum("status", "nope", validStatuses)
	if err == nil {
		t.Fatal("expected an error")
	}
	for _, v := range validStatuses {
		if !strings.Contains(err.Error(), v) {
			t.Errorf("error %q does not mention allowed value %q", err.Error(), v)
		}
	}
}

func TestValidatePatch(t *testing.T) {
	tests := []struct {
		name    string
		patch   map[string]interface{}
		wantErr string // substring of the error, "" means no error
	}{
		{"valid status", map[string]interface{}{"status": "blocked"}, ""},
		{"valid everything", map[string]interface{}{"title": "T", "description": "d", "status": "done", "priority": "low"}, ""},
		{"null description clears it", map[string]interface{}{"description": nil}, ""},
		{"unknown keys are ignored", map[string]interface{}{"id": 99, "nope": true}, ""},
		{"bad status", map[string]interface{}{"status": "nope"}, "status must be one of"},
		{"bad priority", map[string]interface{}{"priority": "urgent"}, "priority must be one of"},
		{"empty title", map[string]interface{}{"title": ""}, "title must not be empty"},
		{"blank title", map[string]interface{}{"title": "   "}, "title must not be empty"},
		{"title is a number", map[string]interface{}{"title": 5}, "title must be a string"},
		{"status is null", map[string]interface{}{"status": nil}, "status must be a string"},
		{"status is a number", map[string]interface{}{"status": 1}, "status must be a string"},
		// Sorted order means the same field is always reported: priority sorts before status.
		{"two bad fields, stable error", map[string]interface{}{"status": "x", "priority": "y"}, "priority must be one of"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := validatePatch(tt.patch)
			if tt.wantErr == "" {
				if err != nil {
					t.Fatalf("unexpected error: %v", err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Fatalf("error = %v, want it to contain %q", err, tt.wantErr)
			}
		})
	}
}

func TestBuildUpdateSingleField(t *testing.T) {
	q, args, err := buildUpdate(map[string]interface{}{"status": "done"}, 7, " RETURNING id")
	if err != nil {
		t.Fatal(err)
	}
	if want := "UPDATE tasks SET status=$1 WHERE id=$2 RETURNING id"; q != want {
		t.Errorf("query = %q, want %q", q, want)
	}
	if want := []interface{}{"done", 7}; !reflect.DeepEqual(args, want) {
		t.Errorf("args = %v, want %v", args, want)
	}
}

func TestBuildUpdateIsDeterministic(t *testing.T) {
	patch := map[string]interface{}{"title": "T", "status": "done", "priority": "low", "description": "d"}
	want, wantArgs, err := buildUpdate(patch, 1, "")
	if err != nil {
		t.Fatal(err)
	}
	// Columns come out alphabetically, whatever Go's map order is on this run.
	if exp := "UPDATE tasks SET description=$1, priority=$2, status=$3, title=$4 WHERE id=$5"; want != exp {
		t.Fatalf("query = %q, want %q", want, exp)
	}
	for i := 0; i < 50; i++ {
		got, gotArgs, _ := buildUpdate(patch, 1, "")
		if got != want || !reflect.DeepEqual(gotArgs, wantArgs) {
			t.Fatalf("run %d differs: %q %v", i, got, gotArgs)
		}
	}
}

func TestBuildUpdateIgnoresUnknownKeys(t *testing.T) {
	// A hostile key must never reach the SQL text; only whitelisted columns may.
	q, args, err := buildUpdate(map[string]interface{}{
		"status":                   "done",
		"id; DROP TABLE tasks; --": "x",
		"project_id":               2,
	}, 3, "")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(q, "DROP") || strings.Contains(q, "project_id") {
		t.Errorf("query contains a non-whitelisted key: %q", q)
	}
	if len(args) != 2 {
		t.Errorf("args = %v, want exactly the status value and the id", args)
	}
}

func TestBuildUpdateErrors(t *testing.T) {
	if _, _, err := buildUpdate(map[string]interface{}{}, 1, ""); !errors.Is(err, errNoUpdatableFields) {
		t.Errorf("empty patch: error = %v, want errNoUpdatableFields", err)
	}
	if _, _, err := buildUpdate(map[string]interface{}{"nope": 1}, 1, ""); !errors.Is(err, errNoUpdatableFields) {
		t.Errorf("only unknown keys: error = %v, want errNoUpdatableFields", err)
	}
	if _, _, err := buildUpdate(map[string]interface{}{"status": "nope"}, 1, ""); err == nil {
		t.Error("invalid status: expected an error")
	}
}

// The Go lists and the database CHECK constraints must say the same thing. If someone
// adds a status to the schema and forgets this file (or the reverse), this fails in CI
// instead of surfacing as a confusing 400 or 500 in production.
func TestAllowedValuesMatchSchema(t *testing.T) {
	data, err := os.ReadFile("../init/postgres/01_schema.sql")
	if err != nil {
		t.Skipf("schema not found (%v): skipping the drift check", err)
	}
	re := regexp.MustCompile(`CHECK \((status|priority) IN \(([^)]*)\)\)`)
	found := map[string][]string{}
	for _, m := range re.FindAllStringSubmatch(string(data), -1) {
		var vals []string
		for _, v := range strings.Split(m[2], ",") {
			vals = append(vals, strings.Trim(strings.TrimSpace(v), "'"))
		}
		found[m[1]] = vals
	}
	for col, want := range map[string][]string{"status": validStatuses, "priority": validPriorities} {
		got, ok := found[col]
		if !ok {
			t.Fatalf("no CHECK constraint for %q found in 01_schema.sql: update this test if the schema format changed", col)
		}
		a, b := append([]string(nil), got...), append([]string(nil), want...)
		sort.Strings(a)
		sort.Strings(b)
		if !reflect.DeepEqual(a, b) {
			t.Errorf("%s: schema allows %v but validate.go allows %v", col, got, want)
		}
	}
}
