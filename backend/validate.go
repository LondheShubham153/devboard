// Input validation and PATCH-query building for the tasks API.
//
// This file imports only the standard library on purpose: it is pure logic with no
// database and no HTTP, so it is trivial to unit-test (see validate_test.go) and has
// nothing to mock. The handlers in main.go call into it before they touch Postgres.
package main

import (
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// The values the database accepts. They mirror the CHECK constraints in
// init/postgres/01_schema.sql, and TestAllowedValuesMatchSchema fails if the two
// ever drift apart. The database stays the last line of defence; checking here
// turns a bad value into a clear 400 for the client instead of an opaque 500.
var (
	validStatuses   = []string{"todo", "in_progress", "blocked", "done"}
	validPriorities = []string{"low", "medium", "high"}
)

// patchableFields is the whitelist of columns a PATCH may touch. These strings end up
// in SQL as column names, so they must only ever come from this list, never from the
// client's JSON keys directly.
var patchableFields = map[string]bool{
	"title": true, "description": true, "status": true, "priority": true,
}

var errNoUpdatableFields = errors.New("no updatable fields")

// validateEnum returns an error naming the allowed values unless value is one of them.
func validateEnum(field, value string, allowed []string) error {
	for _, a := range allowed {
		if value == a {
			return nil
		}
	}
	return fmt.Errorf("%s must be one of: %s", field, strings.Join(allowed, ", "))
}

// validatePatch checks the editable fields of a PATCH body. Unknown keys are ignored
// (as before); known keys must be strings, with status and priority in their allowed
// sets and title non-empty. A null description is allowed and clears it.
func validatePatch(patch map[string]interface{}) error {
	// Sorted so that when several fields are wrong the same one is always reported.
	for _, field := range sortedKeys(patch) {
		if !patchableFields[field] {
			continue
		}
		raw := patch[field]
		if raw == nil && field == "description" {
			continue
		}
		s, ok := raw.(string)
		if !ok {
			return fmt.Errorf("%s must be a string", field)
		}
		switch field {
		case "title":
			if strings.TrimSpace(s) == "" {
				return errors.New("title must not be empty")
			}
		case "status":
			if err := validateEnum(field, s, validStatuses); err != nil {
				return err
			}
		case "priority":
			if err := validateEnum(field, s, validPriorities); err != nil {
				return err
			}
		}
	}
	return nil
}

// buildUpdate turns a validated PATCH body into "UPDATE tasks SET ... WHERE id=$n"
// plus its arguments. Values are always passed as $n parameters; only whitelisted
// column names are ever written into the SQL text.
//
// Columns are emitted in sorted order, so the same PATCH always produces the same
// statement text. (Go's map iteration order is random, and a statement that changes
// shape on every call spreads one query across many traces in Tempo.)
func buildUpdate(patch map[string]interface{}, id int, returning string) (string, []interface{}, error) {
	if err := validatePatch(patch); err != nil {
		return "", nil, err
	}
	sets := []string{}
	args := []interface{}{}
	for _, k := range sortedKeys(patch) {
		if !patchableFields[k] {
			continue
		}
		args = append(args, patch[k])
		sets = append(sets, k+"=$"+strconv.Itoa(len(args)))
	}
	if len(sets) == 0 {
		return "", nil, errNoUpdatableFields
	}
	args = append(args, id)
	query := "UPDATE tasks SET " + strings.Join(sets, ", ") +
		" WHERE id=$" + strconv.Itoa(len(args)) + returning
	return query, args, nil
}

func sortedKeys(m map[string]interface{}) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
