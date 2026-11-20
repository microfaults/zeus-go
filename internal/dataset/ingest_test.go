package dataset

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// newIngestStore returns a store holding one empty dataset with id "ds".
func newIngestStore(t *testing.T) *Store {
	t.Helper()
	s := NewStore()
	if err := s.Register(&Dataset{ID: "ds", Name: "ds", Source: "upload", TTL: time.Hour}); err != nil {
		t.Fatalf("register: %v", err)
	}
	return s
}

// ingestChildEnv marks the child process in which
// TestIngestNDJSON_MalformedLineEndsIngest runs its ingest. An ingest that
// spins on the bad line appends an error on every turn and cannot be stopped
// from outside its goroutine. In a child process the guard firing ends the
// whole process, so nothing keeps allocating in the test binary that goes on
// to run the other tests.
const ingestChildEnv = "ZEUS_TEST_INGEST_CHILD"

func TestIngestNDJSON_MalformedLineEndsIngest(t *testing.T) {
	if os.Getenv(ingestChildEnv) != "1" {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^"+t.Name()+"$", "-test.v")
		cmd.Env = append(os.Environ(), ingestChildEnv+"=1")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("ingest in child process: %v\n%s", err, out)
		}
		if !strings.Contains(string(out), "--- PASS: "+t.Name()) {
			t.Fatalf("child process did not run the test:\n%s", out)
		}
		return
	}

	body := `{"pool":"p","rows":[{"a":1}]}` + "\n" +
		"not-json\n" +
		`{"pool":"p","rows":[{"a":2}]}` + "\n"
	store := newIngestStore(t)

	type outcome struct {
		res *IngestResult
		err error
	}
	done := make(chan outcome, 1)
	go func() {
		res, err := IngestNDJSON(store, "ds", strings.NewReader(body))
		done <- outcome{res, err}
	}()

	var got outcome
	select {
	case got = <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("IngestNDJSON did not return within 2s")
	}
	if got.err != nil {
		t.Fatalf("IngestNDJSON: %v", got.err)
	}
	if got.res.TotalRows != 1 {
		t.Errorf("TotalRows = %d, want 1", got.res.TotalRows)
	}
	if len(got.res.Errors) != 1 {
		t.Fatalf("Errors = %q, want exactly one", got.res.Errors)
	}
	if !strings.HasPrefix(got.res.Errors[0], "line 2:") {
		t.Errorf("Errors[0] = %q, want prefix %q", got.res.Errors[0], "line 2:")
	}
}

func TestIngestNDJSON_TypeErrorContinues(t *testing.T) {
	body := `{"pool":5}` + "\n" +
		`{"pool":"p","rows":[{"a":1}]}` + "\n"

	res, err := IngestNDJSON(newIngestStore(t), "ds", strings.NewReader(body))
	if err != nil {
		t.Fatalf("IngestNDJSON: %v", err)
	}
	if res.TotalRows != 1 {
		t.Errorf("TotalRows = %d, want 1", res.TotalRows)
	}
	if len(res.Errors) != 1 {
		t.Fatalf("Errors = %q, want exactly one", res.Errors)
	}
	if !strings.HasPrefix(res.Errors[0], "line 1:") {
		t.Errorf("Errors[0] = %q, want prefix %q", res.Errors[0], "line 1:")
	}
}
