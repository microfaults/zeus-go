package dataset

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

// IngestResult summarises the outcome of an NDJSON ingest operation.
type IngestResult struct {
	PoolCounts map[string]int `json:"pool_counts"`
	TotalRows  int            `json:"total_rows"`
	Errors     []string       `json:"errors"`
}

// ndjsonLine is the expected shape of each line in the NDJSON stream.
type ndjsonLine struct {
	Pool string           `json:"pool"`
	Rows []map[string]any `json:"rows"`
}

// IngestNDJSON reads newline-delimited JSON from reader and appends each batch
// of rows to the corresponding pool in the dataset identified by datasetID.
// Each line must be: {"pool":"<name>","rows":[{...},...]}
//
// Blank lines are skipped. A line that is valid JSON but has the wrong shape (a
// field of the wrong type, a missing pool name) is recorded in Errors and
// skipped, and the ingest goes on. Any other decode error (a line that is not
// JSON, such as a stray "}" or "]"; a truncated last line; a failed read) is
// recorded in Errors and ends the ingest: no line after it is ingested, and
// rows from the lines before it stay in the dataset.
func IngestNDJSON(store *Store, datasetID string, reader io.Reader) (*IngestResult, error) {
	if _, ok := store.Get(datasetID); !ok {
		return nil, fmt.Errorf("dataset: id %q not found", datasetID)
	}

	result := &IngestResult{
		PoolCounts: make(map[string]int),
	}

	dec := json.NewDecoder(reader)
	lineNum := 0
	for {
		var line ndjsonLine
		err := dec.Decode(&line)
		// Decode skips blank lines and returns io.EOF only when nothing but
		// whitespace is left. (Looping on dec.More instead stops silently at
		// a stray "}" or "]", dropping the lines after it.)
		if err == io.EOF {
			break
		}
		lineNum++
		if err != nil {
			result.Errors = append(result.Errors, fmt.Sprintf("line %d: %v", lineNum, err))
			// A type error leaves the decoder after the value, so the next
			// line can be read. Any other error sticks: every later Decode
			// returns it again without consuming input, so going on would
			// append errors until memory runs out.
			var typeErr *json.UnmarshalTypeError
			if errors.As(err, &typeErr) {
				continue
			}
			break
		}
		if line.Pool == "" {
			result.Errors = append(result.Errors, fmt.Sprintf("line %d: missing pool name", lineNum))
			continue
		}
		if len(line.Rows) == 0 {
			continue
		}
		if err := store.AddRows(datasetID, line.Pool, line.Rows); err != nil {
			result.Errors = append(result.Errors, fmt.Sprintf("line %d: %v", lineNum, err))
			continue
		}
		result.PoolCounts[line.Pool] += len(line.Rows)
		result.TotalRows += len(line.Rows)
	}

	return result, nil
}
