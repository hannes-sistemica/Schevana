# Chat: an agent in the world

`(chat)` opens a chat with an LLM whose one tool evaluates Scheme in "/",
the environment a REPL window uses. The agent can look at anything the
desktop is and change it, as you can at a REPL: open windows, recolor the
theme, define an app, read the docs. Every form it sends shows in the
window as it runs, with what came back, and Escape stops the turn.

```scheme
(chat)                                     ; opens the window, or focuses it
```

## The model and the endpoint

The chat asks an OpenAI-compatible endpoint (vLLM, LiteLLM, OpenAI, ...)
for a chat completion, streamed. The endpoint is `SCHEVANA_LLM_URL`, or
`LLM_BASE_URL`, up to its `/v1`, with the key in `LLM_API_KEY`; the
model is `LLM_MODEL`, until `llm-model-set!` names another:

```scheme
(llm-model-set! "deepseek-v4.1-flash")
(llm-model)                                ; => "deepseek-v4.1-flash"
```

The model has to call tools (OpenAI's `tools`). A page in a browser
asks its own server instead, at `llm`: schevana-server relays that to
`LLM_BASE_URL` and adds the key there, so that the page never holds it,
and answers the model `default` with its own `SCHEVANA_LLM_MODEL`
([web/README.md](../web/README.md)).

## A turn

What you send goes to the model with everything said before. While its
answer calls the tool, each call runs as a process, for 30 seconds at
most (`chat-limit-ms`), and what it gives back is the Debug REPL's
answer, with a warning printed and the call going on, as at a REPL:

```
(ok "what it printed" ("a value, as text" ...) ms)
(error "what went wrong" "what it printed" ms)
(killed "what it printed" ms)
```

Then the model is asked again with that answer, until it answers in
words alone, up to 40 times a turn (`chat-most-steps`): at the last
step, it is told so and asked to say what it did and what is left, with
no tool to call. Its text and its reasoning show as they stream in. An
answer that fails, as when the endpoint drops the line, is asked for
once more.

## What's kept

The conversation is kept in `~/.schevana-chat.ss` after every turn, and a
chat opened again, in this session or a later one, goes on from it;
Ctrl+L starts a new one. What the agent only defines at the REPL is gone
when the world restarts, as yours is; what should last it writes as files
under `~/.schevana.d`, which load at every start
([APPS.md](APPS.md)). In a browser, the home is the user's on the server
that serves the page, so all of it follows them to any browser
([web/README.md](../web/README.md)).

It changes Schevana's own code, this chat's too, through
`(schevana services self)`: a change goes to the user's copy of the
library in `~/.schevana.d/lib`, which shadows the tree's, and can be
undone a change at a time ([AGENT.md](AGENT.md)). An open chat takes its
new code at once.

The agent has the world's whole power, as a REPL does: it can redefine
the core, and outside a browser it can read and write your files. Watch
what it runs, and stop a turn that goes somewhere you didn't mean.

## JSON

The chat speaks JSON with the endpoint through a kit of its own: an object
is an association list with symbol keys, an array a vector, and null the
symbol `null`.

```scheme
(json-text '((role . "user") (content . "hi")))
; => "{\"role\":\"user\",\"content\":\"hi\"}"
(json-ref (json-parse "{\"choices\":[{\"text\":\"ok\"}]}") 'choices 0 'text)
; => "ok"
```
