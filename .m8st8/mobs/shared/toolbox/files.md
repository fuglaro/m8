* :toolbox::list
  > > List the contents of a directory
  >
  > :shield:workbench
  > :shield:secure contain-reads no-writes
  > `m8` `call` `m8` `munge` `read` `--` `{{path|}}`
  > * `path` **string**
  >   Path of the directory to inspect (relative, absolute, or ~).
  >   Use ./ for the project root

* :toolbox::grep
  > > Grep search inside files matching a glob.
  > > Glob descent skips hidden path components unless named explicitly
  >
  > :shield:workbench
  > :shield:secure contain-reads no-writes
  > `m8` `call` `m8` `munge` `{{pages}}` `scan` `{{pattern|--regex}}` `{{path|--glob}}`
  > * `pattern` **string**
  >   Regex to search content using a Perl-style pattern (no
  >   backrefs, lookaround, or multi-line matching)
  > * `path?` **string**
  >   Glob match for files with ** and * expansion (relative,
  >   absolute, or ~) e.g: src/**/*.js
  > * `pages?` **string**
  >   Paginate output to browse through many matches e.g: 11-20

* :toolbox::glob
  > > Find files
  >
  > :shield:workbench
  > :shield:secure contain-reads no-writes
  > `m8` `call` `m8` `munge` `{{pages}}` `scan` `{{pattern|--glob}}`
  > * `pattern` **string**
  > * `pages?` **string**
  >   Paginate output to browse through many matches e.g: 11-20

* :toolbox::read
  > > Read the contents of a text file.
  > > Read the whole file, or use pages to read a range at a time
  > > or a number of pages starting at a string match anchor
  >
  > :shield:workbench
  > :shield:secure contain-reads no-writes
  > `m8` `call` `m8` `munge` `{{pages}}` `read` `{{offset}}` `{{limit}}` `{{byte_cap|--byte-cap}}` `--` `{{path|}}`
  > * `path` **string**
  >   Path of the file to read (relative, absolute, or ~)
  > * `pages?` **string**
  >   Page range to read e.g: 10-10 or 11-20 or 21-100 or
  >   2@string_match to read 2 pages starting at string_match.
  >   About 30 lines per page, fewer when lines are very long
  > * `offset?` **integer**
  >   Alternative starting page indexed by line number
  > * `limit?` **integer**
  >   Line count limit of returned range

* :toolbox::edit
  > > Edit a file. Either replace matches of an old_string, or
  > > leave old_string empty to append into a new or existing file.
  > > Attempt exact matches to avoid falling below match tolerance.
  > > Must only match once if using multiple lines to replace.
  > > Pages may be used to scope matches
  >
  > :shield:workbench
  > :shield:secure contain-reads
  > `m8` `call` `--md` `m8` `munge` `{{pages}}` `write` `--near` `1` `--trim` `{{offset}}` `{{limit}}` `{{old_string|--old}}` `--` `{{path|}}` `{{new_string|}}`
  > * `path` **string**
  >   Path of the file to edit or create (relative, absolute, or ~)
  > * `old_string?` **string**
  >   The text to replace. Omit to write or append
  > * `new_string` **string**
  >   The text to insert
  > * `pages?` **string**
  >   Page range to scope the matches during replace e.g.
  >   10-10 or 11-20 or 21-100 or 2@string_match to
  >   scope within 2 pages starting at string match
  > * `offset?` **integer**
  >   Alternative starting page indexed by line number
  > * `limit?` **integer**
  >   Line-count-based scope limit
