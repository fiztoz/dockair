// pgquery is a disposable acceptance-test client, not an application client.
package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"time"

	_ "github.com/lib/pq"
)

func main() {
	if len(os.Args) < 2 {
		fail("missing query")
	}
	// lib/pq reads PGHOST, PGUSER, PGPASSWORD, and PGDATABASE itself.
	db, err := sql.Open("postgres", "sslmode=disable connect_timeout=5")
	if err != nil {
		fail("database configuration failed")
	}
	defer db.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	args := make([]any, len(os.Args)-2)
	for i, value := range os.Args[2:] {
		args[i] = value
	}
	rows, err := db.QueryContext(ctx, os.Args[1], args...)
	if err != nil {
		fail("database query failed")
	}
	defer rows.Close()
	columns, err := rows.Columns()
	if err != nil {
		fail("reading result columns failed")
	}
	result := make([][]any, 0)
	for rows.Next() {
		values := make([]any, len(columns))
		dest := make([]any, len(columns))
		for i := range values {
			dest[i] = &values[i]
		}
		if rows.Scan(dest...) != nil {
			fail("reading result row failed")
		}
		for i, value := range values {
			if data, ok := value.([]byte); ok {
				values[i] = string(data)
			}
		}
		result = append(result, values)
	}
	if rows.Err() != nil {
		fail("reading results failed")
	}
	if json.NewEncoder(os.Stdout).Encode(result) != nil {
		fail("encoding results failed")
	}
}

func fail(message string) {
	fmt.Fprintln(os.Stderr, message)
	os.Exit(1)
}
