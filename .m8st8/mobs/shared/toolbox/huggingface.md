* :toolbox::hf_fs
  > > When to use: Hugging Face Hub models, datasets, Spaces, collections, papers, daily papers, today's trending models, current paper leaderboard, docs; list and read repository files, model and dataset cards (README, license).
  > >
  > > Examples:
  > >   {"operations":[{"cmd":"ls","args":["hf://models/trending","--limit","10"]}]}
  > >   {"operations":[{"cmd":"ls","args":["hf://papers/trending"]}]}
  > >   {"operations":[{"cmd":"ls","args":["hf://papers/daily/latest"]}]}
  > >   {"operations":[{"cmd":"cat","args":["hf://papers/2501.00001/paper.md"]}]}
  > >   {"operations":[{"cmd":"search","args":["hf://models","--tag","base_model:finetune:org/repo"]}]}
  > >
  > > Use hf_fs for Hugging Face Hub filesystem operations. Call it with operations, an array of {cmd, args} items; multiple operations may be submitted together.
  > >
  > > Usage:
  > >   {"operations":[{"cmd":"ls","args":["hf://models/org/repo"]}]}
  > >
  > > Grammar; each string below is one args array item:
  > >   ls     URI [--recursive] [--glob GLOB] [--type TYPE] [--sort SORT] [--limit N]
  > >   cat    URI [--offset N] [--max-bytes N]
  > >   attach URI [--max-bytes N]
  > >   stat   URI
  > >   find   URI [--name GLOB] [--path GLOB] [--type TYPE] [--limit N]
  > >   search URI [QUERY] [--type TYPE] [--sort SORT] [--tag TAG] [--kind mcp] [--limit N]
  > >
  > > COMMAND = ls|cat|attach|stat|find|search.
  > > TYPE = file|dir|repo|bucket|collection|paper|link.
  > > SORT = createdAt|downloads|likes|lastModified|likes30d|trendingScore|mainSize|id|trending|upvotes.
  > > URI is a canonical hf:// URI. QUERY and GLOB are each one string.
  > >
  > > Use search for resource discovery, not repository-content search; ls for a known directory, find for recursive file discovery by name/path (not file contents), stat for filesystem metadata or an uncertain target type, cat for text contents, and attach for a complete JPEG, PNG, or WebP image. When the request gives an exact text-file URI, use cat directly; do not add ls or stat first. stat does not read the contents of JSON, Markdown, or other text files.
  > >
  > > Search scopes: hf://models[/OWNER], hf://datasets[/OWNER], hf://spaces[/OWNER], hf://collections[/OWNER], hf://papers, and hf://docs[/...]. Repository and repository-file scopes are not supported: search a resource root or owner scope to discover resources; use find for file discovery within a repository or cat for a known text file. Paper and documentation search require QUERY. --tag filters models, datasets, and Spaces by Hub tag (repeatable; all must match) and applies only to hf://models|datasets|spaces[/OWNER]; omit QUERY when the tag already identifies the target, because QUERY also filters repository names. Derived models carry base_model:ID and base_model:RELATION:ID tags, where RELATION is finetune, adapter, merge, or quantized. --kind applies only to hf://spaces[/OWNER]; the only valid --kind value is mcp, which selects MCP Spaces. Tag families are documented at hf://README.md.
  > > Use ls hf://models/trending, hf://datasets/trending, hf://spaces/trending, or hf://papers/trending for trending listings.
  > > hf://papers/ID is a paper directory, not paper text. Use cat hf://papers/ID/paper.md for paper text and cat hf://papers/ID/metadata.json for metadata. No preliminary listing is needed for these known paths. Use ls hf://papers/ID to discover other resources.
  > > Omit --limit, --sort, and --type unless the request requires them. Limits and path-specific behavior are documented at hf://README.md. Issue one hf_fs call.
  > >
  > > Links: hf://models|datasets|spaces/OWNER/NAME/PATH maps to https://huggingface.co[/datasets|/spaces]/OWNER/NAME/resolve/main/PATH (buckets: https://huggingface.co/buckets/OWNER/NAME/resolve/PATH); URL-encode each path segment. arXiv ids (for example 2502.16161) link papers, models and datasets.
  >
  > :shield:ask
  > `m8` `call` `--no-wrap` `m8` `mcp` `tool-call` `hf_fs` `{{|--arguments}}` `--` `m8` `service` `connect` `huggingface` `0`
  > * `operations` **object[],minItems:1,maxItems:30**
  >   One or more filesystem operations.
  > * `operations.cmd` **ls|cat|attach|stat|find|search**
  >   Command to execute.
  > * `operations.args` **string[]**
  >   Command arguments. First item must be a canonical hf:// URI. One argument per array item.

* :toolbox::hf_fs

* :toolbox::hub_repo_details
  > > Get details for one or more Hugging Face repos (model, dataset, or space): card metadata, license, downloads, files, Space hardware/status, dataset configs, splits, columns and preview rows. Auto-detects type unless specified. For datasets, use operations: overview, dataset_structure, dataset_preview. Use dataset_structure first to discover configs, splits, sizes, and schema. Use dataset_preview only when config and split are known, unless the dataset has a single config/split.
  >
  > :shield:ask
  > `m8` `call` `--no-wrap` `m8` `mcp` `tool-call` `hub_repo_details` `{{|--arguments}}` `--` `m8` `service` `connect` `huggingface` `0`
  > * `repo_ids` **string[],minItems:1,maxItems:10**
  >   Repository IDs, usually in owner/name format.
  > * `repo_type?` **model|dataset|space**
  > * `operations?` **overview|dataset_structure|dataset_preview[]**
  >   Details to return: overview, dataset_structure, or dataset_preview. Defaults to ["overview"].
  > * `config?` **string**
  >   Dataset Viewer config for dataset_preview.
  > * `split?` **string**
  >   Dataset Viewer split for dataset_preview.
  > * `offset?` **integer,minimum:0,maximum:9007199254740991**
  >   Row offset for dataset_preview.
  > * `limit?` **integer,minimum:-9007199254740991,maximum:9007199254740991**
  >   Row count for dataset_preview. Defaults to 5 and is clamped to 1–100.

* :toolbox::hub_repo_details

