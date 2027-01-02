package main

import (
	"fmt"
	"io"
	"time"
)

// writeMetrics writes Prometheus text for the recast check's textfile, and
// fails when the daemon isn't keeping up.
func writeMetrics(w io.Writer, s Status, poll time.Duration) error {
	stuck, ready := 0, 0
	for _, t := range s.Torrents {
		if t.Stuck {
			stuck++
		}
		if t.Delete {
			ready++
		}
	}
	for _, m := range []struct {
		name, help string
		v          int64
	}{
		{"recast_queue_files", "Library files waiting to be encoded, backfill included.", int64(len(s.Queue))},
		{"recast_failed_files", "Library files whose encode failed.", int64(len(s.Failed))},
		{"recast_review_files", "Originals that need a person to look.", int64(len(s.Review))},
		{"recast_torrents_stuck", "Torrents past their timeout below the required level.", int64(stuck)},
		{"recast_torrents_ready", "Torrents whose seeding is over and that are to be deleted.", int64(ready)},
		{"recast_encodes", "Files encoded so far.", int64(s.Encodes)},
		{"recast_saved_bytes", "Library size before minus after, over all encodes.", s.Before - s.After},
	} {
		fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s gauge\n%s %d\n", m.name, m.help, m.name, m.name, m.v)
	}
	if s.At.IsZero() {
		return fmt.Errorf("no complete look at the library yet; last error: %s", s.LastError)
	}
	if age := time.Since(s.At); age > 3*poll+10*time.Minute {
		return fmt.Errorf("last complete look was %s ago; last error: %s", age.Round(time.Minute), s.LastError)
	}
	if len(s.Failed) >= 5 {
		return fmt.Errorf("%d files failed to encode, see `recast status`", len(s.Failed))
	}
	return nil
}
