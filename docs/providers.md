# Providers and models

`~/.agents/providers.yaml` says where models are served:

```yaml
zai:
  api_base: https://api.z.ai/api/coding/paas/v4
  api_key: ${Z_AI_API_KEY}
  models:
    - glm-5.4: 200000      # its context window, if you want to give it
    - glm-5.3-flash
local:
  api_base: http://localhost:11434/v1
```

- `api_base` is any OpenAI-compatible endpoint with streaming
  `/chat/completions`.
- `api_key` names a variable, looked up in the environment, then in
  zigharness's `.env` files, then in `~/.agents/.env`. A key written out in
  this file is refused, so the file can be shared. Leave it out for a
  server that needs none.
- `models` may be left out: the server is then asked (`GET /models`) when
  you open the menu.

It is a small part of YAML: what is shown here, `[a, b]` lists, quotes and
comments. Anything else is an error that names the line. Only your own file
is read, never a project's, because it decides where your keys are sent.

## Naming a model

`provider/model`, such as `zai/glm-5.4`, is exact. A bare name means the
provider that lists it; else the server of `ZIGHARNESS_BASE_URL`; else the
only provider there is. This holds wherever a model is named: `/model`,
`ZIGHARNESS_MODEL`, and a specialist's `model:`.

## Which one is used

`/model NAME` switches this session, which keeps it when resumed. A new
session takes the first of:

1. `ZIGHARNESS_MODEL` in the process environment (this wins on resume too)
2. what `/model NAME --default` saved, in `~/.zigharness/model`
3. `ZIGHARNESS_MODEL` in a `.env` file
4. the first model listed in `providers.yaml` by a provider whose key is set

Without a `providers.yaml`, `ZIGHARNESS_BASE_URL`, `ZIGHARNESS_API_KEY` and
`ZIGHARNESS_MODEL` are all it takes.
