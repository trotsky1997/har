# Optional: persist token usage for har-web's footer

har-web shows real token counts and cost in its footer if `chat.sh` records the API's `usage`
block per turn. This is a small, self-contained change to `chat.sh` - useful on its own, and
independent of har-web.

Two edits:

**1. Ask the API to report usage** - add `stream_options` to the request payload
(the `jq` object built around line 540):

```diff
-		{model:$model,tools:$tools[0],tool_choice:"auto",stream:true,messages:.}
+		{model:$model,tools:$tools[0],tool_choice:"auto",stream:true,stream_options:{include_usage:true},messages:.}
```

**2. Save the usage chunk** - in the SSE parse loop's `else` branch (where a decoded `$event`
is processed), write the final chunk's `.usage` to the persistent session dir. The usage
arrives on the final streamed chunk (empty `choices`, populated `usage`):

```diff
 				else
+					# persist the API's token usage for downstream tooling (e.g. har-web)
+					usage_json=$(command jq -c '.usage // empty' <<<"$event" 2>/dev/null)
+					if [[ -n $usage_json && $usage_json != null ]]; then
+						printf '%s' "$usage_json" >"$(command dirname "$messages")/usage.json" 2>/dev/null || :
+					fi
 					while IFS=$'\t' read -r kind value tool_argument; do
```

`$messages` is the session's `messages.json` path, so `dirname "$messages"` is the persistent
session directory har-web reads. The file holds the most recent turn's
`{prompt_tokens, completion_tokens, total_tokens}`.
