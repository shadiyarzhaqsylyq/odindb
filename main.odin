// Command line entry point: the SQL shell and the .slt test runner.
package main

import "slt"
import bustub "src"
import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:terminal"
import "core:time"
import "core:unicode/utf8"

USAGE :: `usage: bustub-odin [options] [file.db]
       bustub-odin test [-v] [--pool-size <n>] file.slt ...

  -c <sql>          run the SQL and exit
  --pool-size <n>   buffer pool frames (default 128, 8 KiB each)
  --no-tables       skip the built-in __mock_* and test_* tables

Without a file the database lives in memory. With one, committed transactions
survive crashes; keep file.db and file.db-wal together.`

main :: proc() {
	if len(os.args) > 1 && os.args[1] == "test" {os.exit(run_tests(os.args[2:]))}
	opt := bustub.Database_Options{mock_tables = true, test_tables = true}
	script := ""
	have_script := false
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		value :: proc(i: ^int) -> string {
			i^ += 1
			if i^ >= len(os.args) {
				fmt.eprintln(USAGE)
				os.exit(2)
			}
			return os.args[i^]
		}
		switch arg {
		case "-h", "--help":
			fmt.println(USAGE)
			return
		case "-c":
			script, have_script = value(&i), true
		case "--pool-size":
			opt.pool_size = strconv.parse_int(value(&i), 10) or_else 0
		case "--no-tables":
			opt.mock_tables, opt.test_tables = false, false
		case:
			if strings.has_prefix(arg, "-") || opt.path != "" {
				fmt.eprintln(USAGE)
				os.exit(2)
			}
			opt.path = arg
		}
	}

	// Test tables would be saved in the user's file, so only add them in memory.
	if opt.path != "" {opt.test_tables = false}
	db: bustub.Database
	if err := bustub.database_open(&db, opt); err != nil {
		fmt.eprintln("error:", err.(bustub.Db_Error).msg)
		os.exit(1)
	}
	session := bustub.session_open(&db)

	ok := true
	if have_script {
		ok = run(session, script, false)
	} else {
		ok = repl(session)
	}
	bustub.session_close(session)
	if !bustub.database_close(&db) {
		fmt.eprintln("warning: the final checkpoint failed; committed data is in the -wal file")
		ok = false
	}
	if !ok {os.exit(1)}
}

run_tests :: proc(args: []string) -> (exit_code: int) {
	files := make([dynamic]string)
	defer delete(files)
	verbose := false
	pool_size := 0
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "-v", "--verbose":
			verbose = true
		case "--pool-size":
			i += 1
			if i < len(args) {pool_size = strconv.parse_int(args[i], 10) or_else 0}
		case:
			append(&files, args[i])
		}
	}
	if len(files) == 0 {
		fmt.eprintln(USAGE)
		return 2
	}
	return 0 if slt.run_files(files[:], pool_size, verbose) else 1
}

repl :: proc(s: ^bustub.Session) -> bool {
	interactive := terminal.is_terminal(os.stdin)
	if interactive {
		fmt.println("BusTub in Odin. End statements with ; and type \\help for help, \\q to quit.")
	}
	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_stream(os.stdin))
	defer bufio.reader_destroy(&reader)
	pending := strings.builder_make()
	defer strings.builder_destroy(&pending)
	all_ok := true
	for {
		if interactive {
			marker := "*" if s.txn != nil else ""
			fmt.printf("bustub%s%s ", marker, "->" if strings.builder_len(pending) > 0 else ">")
		}
		line, err := bufio.reader_read_string(&reader, '\n')
		defer delete(line)
		text := strings.trim_space(line)
		if strings.builder_len(pending) == 0 && strings.has_prefix(text, "\\") {
			if text == "\\q" {return all_ok}
			if !run(s, text, interactive) {all_ok = false}
		} else if text != "" {
			strings.write_string(&pending, line)
			if complete(strings.to_string(pending)) || err != nil {
				if !run(s, strings.to_string(pending), interactive) {all_ok = false}
				strings.builder_reset(&pending)
			}
		}
		if err != nil {
			if err != io.Error.EOF {return false}
			if strings.builder_len(pending) > 0 {if !run(s, strings.to_string(pending), interactive) {all_ok = false}}
			if interactive {fmt.println()}
			return all_ok
		}
	}
}

// A statement is complete once its last token is a semicolon. Lexing decides,
// so semicolons inside strings and comments do not count.
complete :: proc(sql: string) -> bool {
	l := bustub.lexer_make(sql)
	last: bustub.Token_Kind
	for {
		t, err := bustub.lexer_next(&l)
		if err != nil {
			msg := err.(bustub.Db_Error).msg
			defer delete(msg)
			return !strings.contains(msg, "unterminated") // let the parser report the rest
		}
		if t.kind == .EOF {return last == .Semicolon}
		last = t.kind
	}
}

run :: proc(s: ^bustub.Session, sql: string, timing: bool) -> bool {
	start := time.tick_now()
	r := bustub.execute(s, sql)
	defer bustub.result_destroy(r)
	elapsed := time.duration_milliseconds(time.tick_since(start))
	for t in r.tables {print_table(t)}
	if r.err != nil {
		e := r.err.(bustub.Db_Error)
		fmt.printfln("ERROR (%v): %s", e.kind, e.msg)
		return false
	}
	if timing {fmt.printfln("%.1f ms", elapsed)}
	return true
}

display_width :: proc(s: string) -> int {return utf8.rune_count_in_string(s)}

print_table :: proc(t: bustub.Result_Table) {
	out: bufio.Writer
	bufio.writer_init(&out, os.to_stream(os.stdout), 1 << 16)
	defer bufio.writer_destroy(&out)
	defer bufio.writer_flush(&out)
	w := bufio.writer_to_stream(&out)

	if t.message {
		for row in t.rows {fmt.wprintln(w, row[0], flush = false)}
		return
	}
	widths := make([]int, len(t.headers))
	defer delete(widths)
	for h, i in t.headers {widths[i] = display_width(h)}
	for row in t.rows {for c, i in row {widths[i] = max(widths[i], display_width(c))}}
	line :: proc(w: io.Writer, cells: []string, widths: []int) {
		for c, i in cells {
			if i > 0 {io.write_string(w, " | ")}
			io.write_string(w, c)
			if i < len(cells) - 1 {for _ in display_width(c) ..< widths[i] {io.write_byte(w, ' ')}}
		}
		io.write_byte(w, '\n')
	}
	line(w, t.headers, widths)
	for n, i in widths {
		if i > 0 {io.write_string(w, "-+-")}
		for _ in 0 ..< n {io.write_byte(w, '-')}
	}
	io.write_byte(w, '\n')
	for row in t.rows {line(w, row, widths)}
	fmt.wprintf(w, "(%d row%s)\n", len(t.rows), "" if len(t.rows) == 1 else "s", flush = false)
}
