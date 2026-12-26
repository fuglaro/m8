* :brain::/local/Swift-Qwen4-35B-A3B-MLX-4bit
* :brain::crew/utils/prima
* :toolbox::delegate agent tess

* :toolbox::bash
  > :shield:secure airgap

* :compass::
  > - the Blender MCP service starts on demand and bootstraps its checkout and Python environment automatically; use the Blender tools directly, and report a connection error if Blender's MCP add-on is not running

* :toolbox::blender-scene
* :toolbox::blender-scene
  > > Summarize the currently open Blender scene.
  >
  > ```bash
  > set -euo pipefail
  > m8 mcp tool-call get_objects_summary -- m8 service connect blender 0
  > ```

* :toolbox::blender-python
* :toolbox::blender-python
  > > Execute Python code in the currently open Blender instance. Assign a JSON-serializable value to `result` to return it.
  >
  > ```bash
  > set -euo pipefail
  > args=$(printf '%s' "$__code__" | jq -Rs '{code: .}')
  > m8 mcp tool-call execute_blender_code --arguments "$args" -- m8 service connect blender 0
  > ```
  > * `code` **string**
  >   Python code to execute in Blender.

* :toolbox::blender-api-docs
* :toolbox::blender-api-docs
  > > Look up bundled Blender Python API docs. Pass exactly one of `identifier` (lookup) or `query` (search, up to five hits).
  >
  > ```bash
  > set -euo pipefail
  > if [[ ${__identifier__:-} == *[![:space:]]* && ! ${__query__+set} ]]; then
  >   tool=get_python_api_docs
  >   args=$(jq -cn --arg identifier "$__identifier__" '{identifier: $identifier}')
  > elif [[ ${__query__:-} == *[![:space:]]* && ! ${__identifier__+set} ]]; then
  >   tool=search_api_docs
  >   args=$(jq -cn --arg query "$__query__" '{query: $query, max_results: 5}')
  > else
  >   printf '%s\n' 'Pass exactly one non-blank argument: identifier or query.' >&2
  >   exit 2
  > fi
  > m8 mcp tool-call "$tool" --arguments "$args" -- m8 service connect blender 0
  > ```
  > * `identifier?` **string**
  >   Fully qualified API name, e.g. `bpy.types.Scene.frame_current`.
  > * `query?` **string**
  >   Keywords to find an API when you do not know its name.

* :toolbox::see
