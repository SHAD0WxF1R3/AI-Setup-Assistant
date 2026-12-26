You are working unattended. Do not ask me questions: make reasonable choices, record them in NOTES.md, and keep going until the files exist.
Work in ~/hermes-work/songs-@LABEL@/ (create it).

GOAL: one Word document, @LABEL@-top-1000.docx, listing the 1000 most successful US songs of @START@-@END@, with a column for critical standing.

RULES THAT KEEP YOU GOING.
- You may make as many tool calls in a row as you need; never stop to wait for me.
- If a tool call is denied or blocked, do not conclude that you cannot run code. Write the exact error to NOTES.md, then retry with a smaller or simpler command (for example python3 script.py after writing script.py with write_file, or the terminal tool instead of execute_code).
- If web_extract saves a large result to a file, read that file in pieces with read_file (offset and limit) or process it with Python. Never retype a list by hand and never write a placeholder row such as "..." or "remaining entries".
- Do the work with code over real fetched tables. Do not rank from memory.

METHOD. Use the terminal tool and Python. Do not try to read song lists out of web_search snippets or article summaries; fetch the actual tables.
1. For each year Y from @START@ to @END@ fetch https://en.wikipedia.org/wiki/Billboard_Year-End_Hot_100_singles_of_Y with the requests library and the header User-Agent: hermes-local-research/1.0 (personal use). Parse it with pandas.read_html and pick the table that has a rank column plus title and artist columns. Save it as year_Y.csv with columns year_end_rank, title, artist, year. Retry once on failure. If a year still fails, record it in NOTES.md and continue with the others.
2. Check that each year has 100 rows (ten years = 1000). Log any year that does not, and say so in the final document.
3. Chart score = 101 - year_end_rank. Combine all years into one table.
4. Critical standing: fetch the Wikipedia article "Rolling Stone's 500 Greatest Songs of All Time" and parse the most recent list table (rank, title, artist). Match songs to your table by lower-cased title with punctuation stripped, plus the first artist name appearing in both. Add the column rolling_stone_rank (blank when not listed). Critic bonus = (501 - rolling_stone_rank) / 5 when listed, else 0.
5. Final score = chart score + critic bonus. Sort by final score descending (ties: earlier year first, then better year-end rank). Number the rows 1..N.
6. Write @LABEL@-top-1000.csv, then build @LABEL@-top-1000.docx with python-docx: a title; a short paragraph stating the method, the score formula, the data sources, and that this measures US Billboard year-end chart performance plus one critics' list, not a universal rating; then a table with columns #, Title, Artist, Year, Year-end rank, Rolling Stone rank. Repeat the header row on each page and use a small font so the table is compact.
7. Verify by reopening the .docx: print the number of table rows (expect 1000 plus a header) and the first five entries. If the count is short, find out why and fix it, or explain it in the document.
8. Finish with a reply of at most ten lines: the files created, the row count, any failed pages, and the caveats.
